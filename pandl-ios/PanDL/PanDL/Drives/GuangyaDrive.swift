import Foundation

// MARK: - GuangyaDrive（光鸭网盘，免登直链）
//
// 协议（聚合源 GuangyaDrive）：
//   1) POST /userres/v1/get_share_access_token  {shareId, code} 等 → data.accessToken
//   2) POST /userres/v1/get_share_page_files_list  {accessToken, shareId, shareCode, page:1, size:100}
//      → data.list / data.files [{fileName, fileId, size, isDir}]
//   3) POST /userres/v1/get_share_download_url  {accessToken, fileId, fileIds:[fid]}
//      → data.downloadUrl / url / link
//   ★ 免登限 100MB 以内，超了服务端回业务错误码。

final class GuangyaDrive: ShareDrive {
    let platform: Platform = .guangya

    private static let api = "https://api.guangyapan.com"
    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private let http = HTTPClient()

    private static func headers() -> [String: String] {
        [
            "User-Agent": ua,
            "Content-Type": "application/json",
            "Accept": "*/*",
            "Origin": "https://www.guangyapan.com",
            "Referer": "https://www.guangyapan.com/",
            "x-client-id": "web",
            "x-sdk-version": "9.1.3",
            "x-protocol-version": "301",
        ]
    }

    private static func split(_ shareURL: String) -> (shareId: String, shareCode: String, pwd: String)? {
        guard let groups = Regex.allGroups(
            #"https?://(?:www\.|h5\.)?guangyapan\.com/s/([0-9A-Za-z_-]+)(?:\?([^\s\"'<>]*))?"#,
            in: shareURL).first, groups.count >= 2 else { return nil }
        let shareId = groups[1]
        guard !shareId.isEmpty else { return nil }
        var shareCode = ""
        var pwd = ""
        if groups.count >= 3, !groups[2].isEmpty {
            var components = URLComponents()
            components.query = groups[2]
            for item in components.queryItems ?? [] {
                if item.name == "shareCode" || item.name == "sharecode" { shareCode = item.value ?? "" }
                if item.name == "code" || item.name == "pwd" { pwd = item.value ?? "" }
            }
        }
        return (shareId, shareCode, pwd)
    }

    private func post(_ path: String, body: [String: Any]) async -> [String: Any] {
        guard let url = URL(string: Self.api + path) else { return [:] }
        guard let resp = try? await http.postJSON(url: url, json: body, headers: Self.headers()) else { return [:] }
        return resp.jsonObject ?? [:]
    }

    private func getToken(shareId: String, shareCode: String, pwd: String) async -> String {
        let bodies: [[String: Any]] = [
            ["shareId": shareId, "code": pwd],
            ["shareId": shareId, "code": pwd, "shareCode": shareCode],
            ["shareId": shareId],
        ]
        for body in bodies {
            let d = await post("/userres/v1/get_share_access_token", body: body)
            let tok = jsonString(jsonDict(d["data"])?["accessToken"])
            if !tok.isEmpty {
                return tok
            }
            // 聚合源逻辑：code 不在 (112, 117, None) 时停止尝试
            let codeInt: Int64? = {
                if let n = d["code"] as? NSNumber { return n.int64Value }
                if let s = d["code"] as? String { return Int64(s) }
                return nil
            }()
            if let c = codeInt, c != 112, c != 117 {
                break
            }
        }
        return ""
    }

    func listFiles(shareURL: String, passcode: String) async throws -> [ShareFile] {
        guard let ctx = Self.split(shareURL) else { throw PanDLError.unsupportedLink }
        let pwd = passcode.isEmpty ? ctx.pwd : passcode
        let tok = await getToken(shareId: ctx.shareId, shareCode: ctx.shareCode, pwd: pwd)
        guard !tok.isEmpty else {
            throw PanDLError.shareExpired(message: "光鸭分享令牌获取失败（链接失效/需验证码）")
        }
        let bodies: [[String: Any]] = [
            ["accessToken": tok, "shareId": ctx.shareId, "shareCode": ctx.shareCode, "page": 1, "size": 100],
            ["accessToken": tok, "shareId": ctx.shareId, "page": 1, "size": 100],
            ["accessToken": tok, "shareCode": ctx.shareCode, "page": 1, "size": 100],
        ]
        for body in bodies {
            let d = await post("/userres/v1/get_share_page_files_list", body: body)
            let data = jsonDict(d["data"])
            var items = jsonArray(data?["list"])
            if items.isEmpty { items = jsonArray(data?["files"]) }
            if items.isEmpty { items = jsonArray(d["list"]) }
            if items.isEmpty { items = jsonArray(d["files"]) }
            if items.isEmpty { continue }
            var out: [ShareFile] = []
            for it in items {
                let name = jsonString(it["fileName"]).isEmpty ? jsonString(it["name"]) : jsonString(it["fileName"])
                guard !name.isEmpty else { continue }
                if (it["isDir"] as? Bool) == true || (it["dir"] as? Bool) == true { continue }
                let fid = jsonString(it["fileId"]).isEmpty ? jsonString(it["id"]) : jsonString(it["fileId"])
                guard !fid.isEmpty else { continue }
                out.append(ShareFile(id: "guangya:\(fid)", name: name, size: jsonInt(it["size"]),
                                     platform: .guangya,
                                     context: ["fid": fid, "token": tok,
                                               "shareId": ctx.shareId, "shareCode": ctx.shareCode]))
            }
            return out
        }
        return []
    }

    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String]) {
        let fid = file.context["fid"] ?? ""
        let token = file.context["token"] ?? ""
        guard !fid.isEmpty, !token.isEmpty else {
            throw PanDLError.noDirectURL(message: "缺少光鸭文件信息")
        }
        let bodies: [[String: Any]] = [
            ["accessToken": token, "fileId": fid, "fileIds": [fid]],
            ["accessToken": token, "fileId": fid],
            ["accessToken": token, "fileIds": [fid]],
        ]
        for body in bodies {
            let d = await post("/userres/v1/get_share_download_url", body: body)
            if let code = d["code"] as? NSNumber, code.intValue != 0, code.intValue != 200 {
                continue
            }
            let data = d["data"]
            var urlString = ""
            if let dict = data as? [String: Any] {
                urlString = jsonString(dict["downloadUrl"]).isEmpty
                    ? (jsonString(dict["url"]).isEmpty ? jsonString(dict["link"]) : jsonString(dict["url"]))
                    : jsonString(dict["downloadUrl"])
            } else if let arr = data as? [[String: Any]], let first = arr.first {
                urlString = jsonString(first["downloadUrl"]).isEmpty
                    ? jsonString(first["url"]) : jsonString(first["downloadUrl"])
            }
            if !urlString.isEmpty, let url = URL(string: urlString) {
                return (url, ["User-Agent": Self.ua, "Referer": "https://www.guangyapan.com/"])
            }
        }
        throw PanDLError.fileTooLarge(message: "光鸭直链获取失败（文件可能超过 100MB 免登上限）")
    }
}
