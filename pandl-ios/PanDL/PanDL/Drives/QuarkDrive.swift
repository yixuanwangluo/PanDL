import Foundation

// MARK: - QuarkDrive（夸克网盘，免登直链）
//
// 协议（quark_dl.py + 聚合源 QuarkDrive）：
//   1) POST /share/sharepage/token  {pwd_id, passcode} → stoken
//   2) GET  /share/sharepage/detail ?pr=ucpro&fr=pc&pwd_id&stoken&pdir_fid&share_fid_token…
//      递归列目录（每项带 fid / share_fid_token / size；file_type 0 = 目录）
//   3) GET  /share/sharepage/rich_text/preview ?fid&fid_token&fr=h5&pr=ucpro&pwd_id&stoken
//      → data.download_url（主通道；video/preview 备通道已死，全 404，不用）
//   备选：POST /file/download?pr=pc&fr=wechat {fids, fids_token, pwd_id, stoken}
//      → data[0].download_url
//
// ★ 关键：share_fid_token 与匿名会话绑定，每次列目录生成新 token、旧 token 即失效
//   （旧 token 取链回 403 code 41020 "转存文件token校验异常"）。
//   所以 directURL 之前必须重新列一遍分享，用刷新后的 token 取链。

final class QuarkDrive: ShareDrive {
    let platform: Platform = .quark

    private static let pcAPI = "https://drive-pc.quark.cn/1/clouddrive"
    private static let tokenURL = pcAPI + "/share/sharepage/token"
    private static let detailURL = pcAPI + "/share/sharepage/detail"
    private static let richPreviewURL = "https://drive.quark.cn/1/clouddrive/share/sharepage/rich_text/preview"
    private static let fileDownloadURL = pcAPI + "/file/download"

    private let http = HTTPClient()
    private var stoken: String?
    private var pwdId: String = ""
    private var passcode: String = ""
    private var shareURL: String = ""

    // MARK: share id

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

    // MARK: token

    private func getStoken() async throws -> String {
        if let s = stoken, !s.isEmpty { return s }
        let url = URL(string: Self.tokenURL + "?__t=\(currentMillis())")!
        let resp = try await http.postJSON(url: url,
                                           json: ["pwd_id": pwdId, "passcode": passcode],
                                           headers: ["Referer": "https://pan.quark.cn",
                                                     "User-Agent": kPCUA])
        guard let data = resp.jsonObject,
              (jsonInt(data["code"]) == 0),
              let st = jsonDict(data["data"]).flatMap({ jsonString($0["stoken"]) }),
              !st.isEmpty else {
            let msg = jsonString(resp.jsonObject?["message"])
            throw PanDLError.shareExpired(message: msg.isEmpty ? "获取分享 token 失败" : msg)
        }
        stoken = st
        return st
    }

    // MARK: list

    /// 列一层目录（带分页）
    private func listDir(pdirFid: String, fidToken: String) async throws -> [[String: Any]] {
        let st = try await getStoken()
        var items: [[String: Any]] = []
        var page = 1
        while true {
            let query: [String: String] = [
                "pr": "ucpro", "fr": "pc",
                "pwd_id": pwdId, "stoken": st,
                "pdir_fid": pdirFid, "force": "0",
                "_fetch_banner": "0", "_fetch_share": "0", "_fetch_total": "1",
                "_sort": "file_type:asc,file_name:asc",
                "share_fid_token": fidToken,
                "_page": "\(page)", "_size": "50",
            ]
            guard let url = URLHelper.url(Self.detailURL, query: query) else { break }
            let resp = try await http.get(url: url, headers: ["Referer": "https://pan.quark.cn",
                                                               "User-Agent": kPCUA])
            guard let data = resp.jsonObject, jsonInt(data["code"]) == 0 else {
                throw PanDLError.invalidResponse(message: "列目录失败")
            }
            let batch = jsonArray(jsonDict(data["data"])?["list"])
            let meta = jsonDict(data["metadata"])
            let size = jsonInt(meta?["_size"])
            let count = jsonInt(meta?["_count"])
            let total = jsonInt(meta?["_total"])
            items.append(contentsOf: batch)
            if count < size || Int64(page) * size >= total { break }
            page += 1
        }
        return items
    }

    private func walk(pdirFid: String, fidToken: String, prefix: String,
                      depth: Int, out: inout [ShareFile]) async throws {
        guard depth <= 12 else { return }
        let items = try await listDir(pdirFid: pdirFid, fidToken: fidToken)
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
                try await walk(pdirFid: fid, fidToken: tok, prefix: path, depth: depth + 1, out: &out)
            } else if !fid.isEmpty {
                out.append(ShareFile(id: "quark:\(fid)", name: path, size: size, platform: .quark,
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
        try await walk(pdirFid: "0", fidToken: "", prefix: "", depth: 0, out: &out)
        return out
    }

    // MARK: direct URL

    private func richPreview(fid: String, fidToken: String) async -> String? {
        guard let st = stoken else { return nil }
        let query: [String: String] = [
            "fid": fid, "fid_token": fidToken,
            "fr": "h5", "pr": "ucpro",
            "pwd_id": pwdId, "stoken": st,
        ]
        guard let url = URLHelper.url(Self.richPreviewURL, query: query) else { return nil }
        let headers = [
            "User-Agent": kGuestUA,
            "Accept": "application/json, text/plain, */*",
            "Referer": "https://vt.quark.cn/",
            "Origin": "https://vt.quark.cn",
            "x-clouddrive-st": "null",
        ]
        guard let resp = try? await http.get(url: url, headers: headers) else { return nil }
        if (resp.header("Content-Type") ?? "").lowercased().contains("text/html") { return nil }
        guard let data = resp.jsonObject, jsonInt(data["code"]) == 0 else { return nil }
        let dl = jsonString(jsonDict(data["data"])?["download_url"])
        return dl.isEmpty ? nil : dl
    }

    private func fileDownload(fid: String, fidToken: String) async -> String? {
        guard let st = stoken else { return nil }
        guard let url = URL(string: Self.fileDownloadURL + "?pr=pc&fr=wechat") else { return nil }
        let body: [String: Any] = [
            "fids": [fid], "fids_token": [fidToken],
            "pwd_id": pwdId, "stoken": st, "speedup_session": "",
        ]
        guard let resp = try? await http.postJSON(url: url, json: body,
                                                  headers: ["Referer": "https://pan.quark.cn",
                                                            "User-Agent": kPCUA]),
              let data = resp.jsonObject else { return nil }
        let arr = data["data"] as? [[String: Any]] ?? []
        let dl = arr.first.flatMap { jsonString($0["download_url"]) } ?? ""
        return dl.isEmpty ? nil : dl
    }

    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String]) {
        // ★ 先重新列一遍分享，刷新 share_fid_token（旧 token 取链必 403）
        let fresh = try await listFiles(shareURL: shareURL, passcode: passcode)
        guard let target = fresh.first(where: { $0.id == file.id }) ?? fresh.first(where: { $0.name == file.name }) else {
            throw PanDLError.noDirectURL(message: "文件已不在分享里")
        }
        let fid = target.context["fid"] ?? file.context["fid"] ?? ""
        let tok = target.context["fidToken"] ?? file.context["fidToken"] ?? ""
        guard !fid.isEmpty else { throw PanDLError.noDirectURL(message: "缺少文件 id") }

        if let dl = await richPreview(fid: fid, fidToken: tok), let url = URL(string: dl) {
            return (url, ["User-Agent": kPCUA, "Referer": "https://pan.quark.cn"])
        }
        if let dl = await fileDownload(fid: fid, fidToken: tok), let url = URL(string: dl) {
            return (url, ["User-Agent": kPCUA, "Referer": "https://pan.quark.cn"])
        }
        throw PanDLError.noDirectURL(message: "直链获取失败")
    }
}
