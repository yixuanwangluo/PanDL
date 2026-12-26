import Foundation

// MARK: - UCDrive（UC 网盘，免登直链）
//
// 与夸克完全对称的一套机制：
//   1) POST https://pc-api.uc.cn/1/clouddrive/share/sharepage/token?__t=  {pwd_id, passcode} → stoken
//   2) GET  /share/sharepage/detail ?pr=UCBrowser&fr=pc&pwd_id&stoken&pdir_fid…
//      （注意：UC 的 detail 不传 share_fid_token）
//   3) POST /file/download?pr=UCBrowser&fr=wechat  {fids, fids_token, pwd_id, stoken}
//      → data[0].download_url（微信客户端匿名通道，无 Cookie/ut/转存）
//   下载请求头：Referer = 直链 + "\\"（CDN 回调鉴权认它，聚合源 play_anonymous 实测）
//
// 同样：取链前先重新列一遍分享，刷新 share_fid_token。

final class UCDrive: ShareDrive {
    let platform: Platform = .uc

    private static let pcAPI = "https://pc-api.uc.cn/1/clouddrive"
    private static let tokenURL = pcAPI + "/share/sharepage/token"
    private static let detailURL = pcAPI + "/share/sharepage/detail"
    private static let fileDownloadURL = pcAPI + "/file/download"

    private let http = HTTPClient()
    private var stoken: String?
    private var pwdId: String = ""
    private var passcode: String = ""
    private var shareURL: String = ""

    private static func parseShareID(from url: String) -> (pwdId: String, passcode: String) {
        var passcode = ""
        if let pwd = Regex.first(#"[?&]pwd=([^&#]+)"#, in: url) {
            passcode = pwd
        }
        var pwdId = url
        if let range = url.range(of: "/s/") {
            pwdId = String(url[range.upperBound...])
        }
        pwdId = pwdId.components(separatedBy: "?").first ?? pwdId
        pwdId = pwdId.components(separatedBy: "#").first ?? pwdId
        pwdId = pwdId.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (pwdId, passcode)
    }

    private func getStoken() async throws -> String {
        if let s = stoken, !s.isEmpty { return s }
        let url = URL(string: Self.tokenURL + "?__t=\(currentMillis())")!
        let resp = try await http.postJSON(url: url,
                                           json: ["pwd_id": pwdId, "passcode": passcode],
                                           headers: ["Referer": "https://drive.uc.cn",
                                                     "User-Agent": kPCUA])
        guard let data = resp.jsonObject,
              let st = jsonDict(data["data"]).flatMap({ jsonString($0["stoken"]) }),
              !st.isEmpty else {
            let msg = jsonString(resp.jsonObject?["message"])
            throw PanDLError.shareExpired(message: msg.isEmpty ? "获取分享 token 失败" : msg)
        }
        stoken = st
        return st
    }

    private func listDir(pdirFid: String) async throws -> [[String: Any]] {
        let st = try await getStoken()
        var items: [[String: Any]] = []
        var page = 1
        while true {
            let query: [String: String] = [
                "pr": "UCBrowser", "fr": "pc",
                "pwd_id": pwdId, "stoken": st,
                "pdir_fid": pdirFid, "force": "0",
                "_page": "\(page)", "_size": "50",
                "_sort": "file_type:asc,file_name:asc",
            ]
            guard let url = URLHelper.url(Self.detailURL, query: query) else { break }
            let resp = try await http.get(url: url, headers: ["Referer": "https://drive.uc.cn",
                                                               "User-Agent": kPCUA])
            guard let data = resp.jsonObject else {
                throw PanDLError.invalidResponse(message: "列目录失败")
            }
            let batch = jsonArray(jsonDict(data["data"])?["list"])
            items.append(contentsOf: batch)
            if batch.count < 50 { break }
            page += 1
        }
        return items
    }

    private func walk(pdirFid: String, prefix: String, depth: Int,
                      out: inout [ShareFile]) async throws {
        guard depth <= 12 else { return }
        let items = try await listDir(pdirFid: pdirFid)
        for it in items {
            let name = jsonString(it["file_name"])
            let fid = jsonString(it["fid"])
            let tok = jsonString(it["share_fid_token"])
            let size = jsonInt(it["size"])
            let isDir: Bool
            if let dir = it["dir"] as? Bool {
                isDir = dir
            } else if let fileType = it["file_type"] as? NSNumber {
                isDir = fileType.intValue == 0
            } else {
                isDir = false
            }
            let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
            if isDir {
                try await walk(pdirFid: fid, prefix: path, depth: depth + 1, out: &out)
            } else if !fid.isEmpty {
                out.append(ShareFile(id: "uc:\(fid)", name: path, size: size, platform: .uc,
                                     context: ["fid": fid, "fidToken": tok,
                                               "pwdId": pwdId, "stoken": stoken ?? ""]))
            }
        }
    }

    func listFiles(shareURL: String, passcode: String) async throws -> [ShareFile] {
        self.shareURL = shareURL
        let (pid, urlPwd) = Self.parseShareID(from: shareURL)
        guard !pid.isEmpty else { throw PanDLError.unsupportedLink }
        pwdId = pid
        self.passcode = passcode.isEmpty ? urlPwd : passcode
        stoken = nil
        var out: [ShareFile] = []
        try await walk(pdirFid: "0", prefix: "", depth: 0, out: &out)
        return out
    }

    private func downloadURLAnon(fid: String, fidToken: String) async -> String? {
        guard let st = stoken else { return nil }
        guard let url = URL(string: Self.fileDownloadURL + "?pr=UCBrowser&fr=wechat") else { return nil }
        let body: [String: Any] = [
            "fids": [fid], "fids_token": [fidToken],
            "pwd_id": pwdId, "stoken": st, "speedup_session": "",
        ]
        let headers = [
            "User-Agent": kPCUA,
            "Accept-Encoding": "identity",
            "Referer": "https://drive.uc.cn",
        ]
        guard let resp = try? await http.postJSON(url: url, json: body, headers: headers),
              let data = resp.jsonObject else { return nil }
        let arr = data["data"] as? [[String: Any]] ?? []
        let dl = arr.first.flatMap { jsonString($0["download_url"]) } ?? ""
        return dl.isEmpty ? nil : dl
    }

    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String]) {
        // ★ 先重新列一遍分享，刷新 share_fid_token
        let fresh = try await listFiles(shareURL: shareURL, passcode: passcode)
        guard let target = fresh.first(where: { $0.id == file.id }) ?? fresh.first(where: { $0.name == file.name }) else {
            throw PanDLError.noDirectURL(message: "文件已不在分享里")
        }
        let fid = target.context["fid"] ?? file.context["fid"] ?? ""
        let tok = target.context["fidToken"] ?? file.context["fidToken"] ?? ""
        guard !fid.isEmpty else { throw PanDLError.noDirectURL(message: "缺少文件 id") }

        guard let dl = await downloadURLAnon(fid: fid, fidToken: tok),
              let url = URL(string: dl) else {
            throw PanDLError.noDirectURL(message: "直链获取失败")
        }
        // CDN 回调鉴权认 Referer = 直链 + "\\"
        return (url, ["User-Agent": kPCUA, "Accept-Encoding": "identity", "Referer": dl + "\\"])
    }
}
