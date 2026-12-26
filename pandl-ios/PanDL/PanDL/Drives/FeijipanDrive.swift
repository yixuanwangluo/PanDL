import Foundation

// MARK: - FeijipanDrive（小飞机网盘，免登直链）
//
// 协议（前端 https://share.feijipan.com/js/app.*.js 逆向）：
//   encryptHex(s) = AES-128-ECB + PKCS7，key = "dingHao-disk-app"，结果大写 HEX
//   列文件 POST /ws/recommend/list ?devType=6&devModel=Chrome&uuid&extra=2&timestamp=&shareId&code&type=0&offset=1&limit=110&referer=
//       → {status:"0", list:[{fileList:[{fileName, fileId, fileSize}]}]}
//   直链 GET /ws/file/redirect ?downloadId=&enable=1&devType=6&uuid&timestamp=&auth=&shareId=
//       → 302 Location 即直链
//   服务端做请求头指纹校验：必须带齐浏览器头（sec-ch-ua / Sec-Fetch-* 等），否则「参数有误」。

final class FeijipanDrive: ShareDrive {
    let platform: Platform = .feijipan

    private static let api = "https://api.feijipan.com/"
    private static let key = Data("dingHao-disk-app".utf8)

    private static let browserHeaders: [String: String] = [
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
        "Accept-Encoding": "gzip, deflate, br, zstd",
        "Accept-Language": "zh-CN,zh;q=0.9",
        "sec-ch-ua": "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
        "sec-ch-ua-mobile": "?0",
        "sec-ch-ua-platform": "\"Windows\"",
        "Sec-Fetch-Dest": "document",
        "Sec-Fetch-Mode": "navigate",
        "Sec-Fetch-Site": "same-site",
        "Sec-Fetch-User": "?1",
        "Upgrade-Insecure-Requests": "1",
    ]

    private let http = HTTPClient()

    private static func uuid() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return String((0..<20).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    private static func encryptHex(_ text: String) -> String? {
        AESUtil.ecbEncryptHex(key: key, text: text)
    }

    func listFiles(shareURL: String, passcode: String) async throws -> [ShareFile] {
        guard let shareId = Regex.first(#"https?://share\.feijipan\.com/s/([A-Za-z0-9]+)"#, in: shareURL) else {
            throw PanDLError.unsupportedLink
        }
        let uuid = Self.uuid()
        guard let timestamp = Self.encryptHex("\(currentMillis())") else {
            throw PanDLError.invalidResponse(message: "加密失败")
        }
        var params: [String: String] = [
            "devType": "6", "devModel": "Chrome", "uuid": uuid,
            "extra": "2", "timestamp": timestamp,
            "shareId": shareId,
            "type": "0", "offset": "1", "limit": "110", "referer": "",
        ]
        if !passcode.isEmpty { params["code"] = passcode }
        guard let url = URLHelper.url(Self.api + "ws/recommend/list", query: params) else {
            throw PanDLError.network(message: "链接无效")
        }
        var headers = Self.browserHeaders
        headers["Referer"] = "https://share.feijipan.com/"
        headers["Origin"] = "https://share.feijipan.com"
        headers["appToken"] = ""
        let resp = try await http.post(url: url, headers: headers)
        guard let data = resp.jsonObject else {
            throw PanDLError.invalidResponse(message: "小飞机返回异常")
        }
        let status = jsonString(data["status"])
        guard status == "0" || status.isEmpty || data["status"] == nil else {
            throw PanDLError.shareExpired(message: "小飞机分享异常（status=\(status)）")
        }
        var out: [ShareFile] = []
        for group in jsonArray(data["list"]) {
            for f in jsonArray(group["fileList"]) {
                let name = jsonString(f["fileName"]).isEmpty ? jsonString(f["fileId"]) : jsonString(f["fileName"])
                let fid = jsonString(f["fileId"])
                let size = jsonInt(f["fileSize"])
                guard !fid.isEmpty else { continue }
                out.append(ShareFile(id: "feiji:\(fid)", name: name, size: size, platform: .feijipan,
                                     context: ["fid": fid, "linkId": shareId, "uuid": uuid]))
            }
        }
        return out
    }

    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String]) {
        let fid = file.context["fid"] ?? ""
        let linkId = file.context["linkId"] ?? ""
        let uuid = file.context["uuid"] ?? Self.uuid()
        guard !fid.isEmpty, !linkId.isEmpty else {
            throw PanDLError.noDirectURL(message: "缺少小飞机文件信息")
        }
        let ms = currentMillis()
        guard let downloadId = Self.encryptHex("\(fid)|"),
              let timestamp = Self.encryptHex("\(ms)"),
              let auth = Self.encryptHex("\(fid)|\(ms)") else {
            throw PanDLError.noDirectURL(message: "加密失败")
        }
        let params: [String: String] = [
            "downloadId": downloadId, "enable": "1", "devType": "6", "uuid": uuid,
            "timestamp": timestamp, "auth": auth, "shareId": linkId,
        ]
        guard let url = URLHelper.url(Self.api + "ws/file/redirect", query: params) else {
            throw PanDLError.network(message: "链接无效")
        }
        var headers = Self.browserHeaders
        headers["Referer"] = "https://share.feijipan.com/s/\(linkId)"
        headers["appToken"] = ""
        let resp = try await http.getNoRedirect(url: url, headers: headers)
        if let loc = resp.header("Location"), !loc.isEmpty, let direct = URL(string: loc) {
            return (direct, ["User-Agent": Self.browserHeaders["User-Agent"] ?? ""])
        }
        throw PanDLError.noDirectURL(message: "小飞机直链获取失败（分享可能已失效或需登录）")
    }
}
