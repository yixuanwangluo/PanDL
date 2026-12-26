import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - LanzouDrive（蓝奏云，免登直链）
//
// 协议（lanzou_guest.py，取自聚合源 LanzouDrive + _lz_* HTTP 层）：
//   提取码页 → POST /filemoreajax.php?file={fid}
//       form {lx:2, fid, uid, puid, pg:1, rep:0, t, k, up:1, ls:1, pwd}
//       → {zt:"1", text:[{id, name_all, size, time, icon}]}
///   文件页 → <iframe src="/fn?..."> → POST {domain1|domain2}
//       form {action:downprocess, websignkey, signs, sign, websign:"", kd, ves:1}
//       → {dom, url} → GET {dom}/file/{url}（先遇 acw_sc__v2 挑战）→ 302 直链
//
// ★ acw_sc__v2：arg1 → box 重排 → 与 "3000176000856006061501533003690027800375" 逐字节 XOR
//   （Python 版 _lz_acw 与页内 JS 逐字核对一致，这里直接移植算法，不跑 JS）
// ★ 挑战绑在连接上：下载站先回挑战页，同一会话内带 cookie 重试才给 302；
//   换会话重发 cookie 也会被再挑战。所以取链的几次请求必须走同一个 URLSession。
// ★ 列表大小是四舍五入的显示值（"4.1 M"/"2.8 M"），与真文件不符；
//   真实大小由 Downloader 在下载前用 Range 0-0 探（HTTPClient.probeSize，
//   即 _lz_true_size 的逻辑：Range 0-0 读 Content-Range，HEAD 读 Content-Length）。

final class LanzouDrive: ShareDrive {
    let platform: Platform = .lanzou

    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.39 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.39"

    private static let browserHeaders: [String: String] = [
        "User-Agent": ua,
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8",
        "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        "Sec-Fetch-Dest": "document",
        "Sec-Fetch-Mode": "navigate",
        "Sec-Fetch-Site": "same-origin",
        "Sec-Fetch-User": "?1",
        "Upgrade-Insecure-Requests": "1",
    ]

    private static let acwBox = [6, 28, 34, 31, 33, 18, 30, 23, 9, 8, 19, 38, 17, 24, 0, 5, 32, 21, 10, 22,
                                 25, 14, 15, 3, 16, 27, 13, 35, 2, 29, 11, 26, 4, 36, 1, 39, 37, 7, 20, 12]
    private static let acwMask = "3000176000856006061501533003690027800375"

    private let http = HTTPClient()

    // MARK: acw

    /// arg1 → acw_sc__v2 cookie 值（与 Python _lz_acw 完全一致）
    static func acw(_ arg1: String) -> String {
        let chars = Array(arg1.utf8)
        var box = [UInt8](repeating: 0, count: chars.count)
        for (i, j) in acwBox.enumerated() where i < chars.count && j < box.count {
            box[j] = chars[i]
        }
        // latin-1 解码：字节值直接对应同码点字符（arg1 只是 [0-9A-Z]，无歧义）
        let h1 = String(bytes: box, encoding: .isoLatin1) ?? ""
        let h1Chars = Array(h1)
        let maskChars = Array(acwMask)
        var out = ""
        var i = 0
        let limit = min(h1Chars.count, maskChars.count) - 1
        while i < limit && i + 2 <= h1Chars.count && i + 2 <= maskChars.count {
            let a = String(h1Chars[i..<(i + 2)])
            let b = String(maskChars[i..<(i + 2)])
            guard let v1 = UInt8(a, radix: 16), let v2 = UInt8(b, radix: 16) else { break }
            out += String(format: "%02x", v1 ^ v2)
            i += 2
        }
        return out
    }

    // MARK: html fetch with acw

    /// GET 页面，自动处理 acw_sc__v2 挑战（最多 8 轮）
    private func getHTML(_ urlString: String, referer: String?) async throws -> (status: Int, text: String) {
        guard let url = URL(string: urlString) else {
            throw PanDLError.network(message: "链接无效")
        }
        var headers = Self.browserHeaders
        if let referer = referer { headers["Referer"] = referer }
        var resp = try await http.get(url: url, headers: headers)
        var text = resp.text
        for _ in 0..<8 {
            guard let arg1 = Regex.first(#"arg1='([0-9A-Z]+)'"#, in: text) else { break }
            let value = Self.acw(arg1)
            if let host = url.host {
                http.setCookie(name: "acw_sc__v2", value: value, domain: host)
            }
            resp = try await http.get(url: url, headers: headers)
            text = resp.text
        }
        return (resp.status, text)
    }

    // MARK: share parsing

    private static func splitShare(_ url: String) -> (host: String, sid: String)? {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        guard let groups = Regex.allGroups(#"^(https?://[^/]+)/(.+)$"#, in: trimmed).first, groups.count >= 3 else { return nil }
        let host = groups[1]
        var path = groups[2]
        path = path.components(separatedBy: "?").first ?? path
        path = path.components(separatedBy: "#").first ?? path
        path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !host.isEmpty, !path.isEmpty else { return nil }
        return (host, path)
    }

    /// v12 单文件提取码页：down_p + ajaxfile.php downprocess（data 带 p:pwd），
    /// 与文件夹提取码页（filemoreajax/ajaxfolder 列文件）是两种协议，不能混。
    private static func isSinglePwdPage(_ text: String) -> Bool {
        text.contains("down_p") && text.contains("downprocess")
            && Regex.first(#"(ajaxfile\.php\?file=\d+)"#, in: text) != nil
    }

    /// 单文件提取码页验码：POST 页面写的 ajaxfile.php（action=downprocess,sign,kd,p）。
    /// 返回 (文件名, {dom}/file/{url})；错码抛 wrongPasscode。
    private func pwdDownprocess(host: String, sid: String, text: String, pwd: String) async throws -> (name: String, dl: String) {
        let ajax = Regex.first(#"url\s*:\s*['"]([^'"]*ajaxfile\.php\?file=\d+)['"]"#, in: text)
            ?? Regex.first(#"['"]([^'"]*ajaxfile\.php\?file=\d+)['"]"#, in: text)
        guard var ajaxPath = ajax, !ajaxPath.isEmpty else {
            throw PanDLError.invalidResponse(message: "单文件提取码页 ajax 地址未找到")
        }
        if ajaxPath.hasPrefix("/") { ajaxPath = host + ajaxPath }
        // sign 变量名随机且可能先赋空值再赋真值：取 data 里 'sign':变量名，
        // 再取该变量最后一次非空赋值；定位不到取页面里最长的 var 字符串兜底。
        var vardefs: [String: String] = [:]
        for groups in Regex.allGroups(#"var\s+(\w+)\s*=\s*(['"])(.*?)\2"#, in: text) where groups.count >= 4 {
            if !groups[3].isEmpty { vardefs[groups[1]] = groups[3] }
        }
        var sign = Regex.first(#"['"]sign['"]\s*:\s*['"]([^'"]+)['"]"#, in: text) ?? ""
        if sign.isEmpty, let svar = Regex.first(#"['"]sign['"]\s*:\s*(\w+)"#, in: text) {
            sign = vardefs[svar] ?? ""
        }
        if sign.isEmpty {
            sign = vardefs.values.max(by: { $0.count < $1.count }) ?? ""
        }
        var kd = Regex.first(#"var\s+kdns\s*=\s*(\d+)"#, in: text) ?? ""
        if kd.isEmpty, let kdvar = Regex.first(#"['"]kd['"]\s*:\s*(\w+)"#, in: text) {
            kd = Regex.first("var\\s+\(kdvar)\\s*=\\s*(\\d+)", in: text) ?? "1"
        }
        if kd.isEmpty { kd = "1" }
        guard !sign.isEmpty, let ajaxURL = URL(string: ajaxPath) else {
            throw PanDLError.invalidResponse(message: "单文件提取码页 sign 未找到")
        }
        let resp = try await http.postForm(
            url: ajaxURL,
            form: ["action": "downprocess", "sign": sign, "kd": kd,
                   "p": pwd.trimmingCharacters(in: .whitespaces)],
            headers: ["Referer": host + "/" + sid, "Origin": host,
                      "X-Requested-With": "XMLHttpRequest",
                      "Accept": "application/json, text/javascript, */*; q=0.01"])
        guard let json = resp.jsonObject else {
            throw PanDLError.invalidResponse(message: "downprocess 返回非 JSON")
        }
        let zt = jsonString(json["zt"])
        guard zt == "1" else {
            let inf = jsonString(json["inf"])
            if inf.contains("密码") || zt == "0" { throw PanDLError.wrongPasscode }
            throw PanDLError.invalidResponse(message: "downprocess zt=\(zt) info=\(inf)")
        }
        let dom = jsonString(json["dom"]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlPart = jsonString(json["url"]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !dom.isEmpty, !urlPart.isEmpty else {
            throw PanDLError.invalidResponse(message: "downprocess 未回直链")
        }
        return (jsonString(json["inf"]), dom + "/file/" + urlPart)
    }

    /// v10：解析失败重试 + 镜像域名兜底（同一分享 id 在 lanzouu/lanzoux/www 均可访问）
    func listFiles(shareURL: String, passcode: String) async throws -> [ShareFile] {
        var urls = [shareURL]
        if let (_, sid) = Self.splitShare(shareURL) {
            for mirror in ["https://www.lanzouu.com", "https://www.lanzoux.com",
                           "https://wwamk.lanzoux.com"] {
                let u = mirror + "/" + sid
                if !urls.contains(u) { urls.append(u) }
            }
        }
        var lastError: Error = PanDLError.invalidResponse(message: "蓝奏解析失败")
        for _ in 0..<2 {
            for u in urls {
                do {
                    return try await listFilesOnce(shareURL: u, passcode: passcode)
                } catch let e as PanDLError {
                    lastError = e
                    switch e {
                    case .wrongPasscode, .shareExpired, .needsPasscode:
                        throw e
                    default:
                        continue
                    }
                }
            }
        }
        throw lastError
    }

    private func listFilesOnce(shareURL: String, passcode: String) async throws -> [ShareFile] {
        guard let (host, sid) = Self.splitShare(shareURL) else {
            throw PanDLError.unsupportedLink
        }
        let root = host + "/"
        let (_, text) = try await getHTML(host + "/" + sid, referer: root)

        if text.contains("取消分享") || text.contains("来晚啦") {
            throw PanDLError.shareExpired(message: "分享已失效")
        }

        let pwd = passcode.isEmpty
            ? (Regex.first(#"[?&]pwd=([A-Za-z0-9]+)"#, in: shareURL) ?? "")
            : passcode

        // --- v12 单文件提取码页：downprocess 验码，inf 即文件名 ---
        if Self.isSinglePwdPage(text) {
            if pwd.isEmpty {
                throw PanDLError.needsPasscode(message: nil)
            }
            let (name, _) = try await pwdDownprocess(host: host, sid: sid, text: text, pwd: pwd)
            let sizeText = Regex.first(#"大小\W*([0-9.]+\s*[BKMG]+)"#, in: text) ?? ""
            return [ShareFile(id: "lanzou:\(sid)", name: name.isEmpty ? sid : name,
                              size: parseDisplaySize(sizeText), platform: .lanzou,
                              context: ["fid": sid, "host": host, "shareId": sid, "pwd": pwd])]
        }

        // --- 需要提取码的页面（文件夹） ---
        if text.contains("filemoreajax.php") || text.contains("ajaxfolder.php")
            || text.contains("pwdload") || text.contains("passwddiv") {
            // 新版页面的变量名每次随机生成，不能写死：先抓所有 var 定义，再从 ajax data 里定位 t/k 引用的变量名
            // v10：变量定义/字段兼容单双引号，t/k 也可能是内联字符串字面量；
            // 接口优先用页面里实际写的（ajaxfolder.php / filemoreajax.php），不再写死。
            var vardefs: [String: String] = [:]
            for groups in Regex.allGroups(#"var\s+(\w+)\s*=\s*(['"])(.*?)\2"#, in: text) where groups.count >= 4 {
                vardefs[groups[1]] = groups[3]
            }
            let fid = Regex.first(#"file=(\d+)"#, in: text)
            let uid = Regex.first(#"['"]uid['"]\s*:\s*['"]([^'"]*)['"]"#, in: text)
            let puid = Regex.first(#"['"]puid['"]\s*:\s*['"]([^'"]*)['"]"#, in: text)
            var ts = Regex.first(#"['"]t['"]\s*:\s*['"]([^'"]*)['"]"#, in: text) ?? ""
            var k = Regex.first(#"['"]k['"]\s*:\s*['"]([^'"]*)['"]"#, in: text) ?? ""
            if ts.isEmpty, let tvar = Regex.first(#"['"]t['"]\s*:\s*(\w+)"#, in: text) {
                ts = vardefs[tvar] ?? ""
            }
            if k.isEmpty, let kvar = Regex.first(#"['"]k['"]\s*:\s*(\w+)"#, in: text) {
                k = vardefs[kvar] ?? ""
            }
            let pageName = Regex.first(#"var\s+in7q1h\s*=\s*'([^']*)'"#, in: text)
            guard let fid = fid, !fid.isEmpty else {
                throw PanDLError.invalidResponse(message: "解析提取码页失败")
            }
            if pwd.isEmpty {
                throw PanDLError.needsPasscode(message: pageName.flatMap { $0.isEmpty ? nil : "文件：\($0)，需要提取码" })
            }
            let form: [String: String] = [
                "lx": "2", "fid": fid, "uid": uid ?? "", "puid": puid ?? "",
                "pg": "1", "rep": "0", "t": ts, "k": k,
                "up": "1", "ls": "1", "pwd": pwd.trimmingCharacters(in: .whitespaces),
            ]
            let headers: [String: String] = [
                "Referer": host + "/" + sid,
                "Origin": host,
                "X-Requested-With": "XMLHttpRequest",
                "Accept": "application/json, text/javascript, */*; q=0.01",
            ]
            // v10：页面实际接口优先，失败再试 ajaxfolder.php / filemoreajax.php
            var endpoints: [String] = []
            for ep in Regex.all(#"['"](/[a-z]*ajax[a-z]*\.php\?file=\d+)['"]"#, in: text)
            where !endpoints.contains(ep) {
                endpoints.append(ep)
            }
            for ep in ["/ajaxfolder.php?file=\(fid)", "/filemoreajax.php?file=\(fid)"]
            where !endpoints.contains(ep) {
                endpoints.append(ep)
            }
            var json: [String: Any]? = nil
            var lastErr = ""
            for ep in endpoints {
                guard let ajaxURL = URL(string: host + ep) else { continue }
                guard let resp = try? await http.postForm(url: ajaxURL, form: form, headers: headers),
                      let jj = resp.jsonObject else {
                    lastErr = "\(ep) 返回非 JSON"
                    continue
                }
                let zt = jsonString(jj["zt"])
                if zt == "1" || zt == "6" || zt == "3" {
                    json = jj
                    break
                }
                lastErr = "\(ep) zt=\(zt) info=\(jsonString(jj["info"]))"
                json = jj
            }
            guard let json = json else {
                throw PanDLError.invalidResponse(message: lastErr.isEmpty ? "提取码接口无响应" : lastErr)
            }
            let zt = jsonString(json["zt"])
            if zt == "3" { throw PanDLError.wrongPasscode }
            guard zt == "1" || zt == "6" else {
                throw PanDLError.invalidResponse(message: lastErr.isEmpty ? "zt=\(zt)" : lastErr)
            }
            let items = jsonArray(json["text"])
            guard !items.isEmpty else {
                throw PanDLError.invalidResponse(message: "分享里没有文件")
            }
            return items.map { it in
                let name = jsonString(it["name_all"])
                let size = parseDisplaySize(it["size"])
                return ShareFile(id: "lanzou:\(jsonString(it["id"]))", name: name, size: size,
                                 platform: .lanzou,
                                 context: ["fid": jsonString(it["id"]), "host": host,
                                           "shareId": sid, "pwd": pwd])
            }
        }

        // --- 无提取码：分享页即文件页 ---
        if text.contains("<iframe") {
            let title = Regex.first(#"<title>(.*?)</title>"#, in: text) ?? ""
            let sizeText = Regex.first(#"大小\W*([0-9.]+\s*[BKMG]+)"#, in: text) ?? ""
            let name = title.replacingOccurrences(of: " - 蓝奏云", with: "").trimmingCharacters(in: .whitespaces)
            return [ShareFile(id: "lanzou:\(sid)", name: name.isEmpty ? sid : name,
                              size: parseDisplaySize(sizeText), platform: .lanzou,
                              context: ["fid": sid, "host": host, "shareId": sid])]
        }

        // --- 文件夹分享：只回子目录链接 ---
        let subs = Regex.all(#"(?:folderlink|mbxfolder).+?href="/([^"]+)""#, in: text)
        if !subs.isEmpty {
            return subs.map { sub in
                ShareFile(id: "lanzou:folder:\(sub)", name: sub, size: 0, platform: .lanzou,
                          isDir: true, context: ["folderURL": host + "/" + sub, "host": host])
            }
        }

        throw PanDLError.invalidResponse(message: "未识别的页面结构")
    }

    // MARK: direct URL

    /// 用同一个 session 拿 /file/ 真实直链（挑战绑在连接上，换会话重发 cookie 也会被再挑战）
    private func dlFinal(_ dl: String, referer: String) async throws -> URL {
        guard let dlURL = URL(string: dl), let host = dlURL.host else {
            throw PanDLError.network(message: "下载链接无效")
        }
        let headers: [String: String] = [
            "User-Agent": Self.ua,
            "Referer": referer,
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        ]
        var resp = try await http.getNoRedirect(url: dlURL, headers: headers)
        for _ in 0..<4 {
            let body = resp.text
            guard let arg1 = Regex.first(#"arg1='([0-9A-Z]+)'"#, in: body) else { break }
            let value = Self.acw(arg1)
            http.setCookie(name: "acw_sc__v2", value: value, domain: host)
            resp = try await http.getNoRedirect(url: dlURL, headers: headers)
        }
        if let loc = resp.header("Location"), !loc.isEmpty, let url = URL(string: loc) {
            return url
        }
        let body = resp.text
        if body.contains("down_r") && body.contains("ajax.php") {
            let file = Regex.first(#"'file'\s*:\s*'([^']+)'"#, in: body)
            let sign = Regex.first(#"'sign'\s*:\s*'([^']+)'"#, in: body)
            let el = Regex.first(#"down_r\((\d+)\)"#, in: body) ?? "2"
            if let file = file, let sign = sign {
                let base = dl.components(separatedBy: "?").first ?? dl
                let ajaxURLString = base.hasSuffix("/") ? base + "ajax.php" : base + "/ajax.php"
                if let ajaxURL = URL(string: ajaxURLString) {
                    let r = try await http.postFormNoRedirect(
                        url: ajaxURL,
                        form: ["file": file, "el": el, "sign": sign],
                        headers: ["Referer": dl, "X-Requested-With": "XMLHttpRequest"])
                    if let json = r.jsonObject, jsonString(json["zt"]) == "1" {
                        let u = jsonString(json["url"])
                        if !u.isEmpty, let url = URL(string: u) {
                            return url
                        }
                    }
                    throw PanDLError.noDirectURL(message: "验证页 ajax 失败")
                }
            }
        }
        if let json = resp.jsonObject {
            let u = jsonString(json["url"])
            if !u.isEmpty, let url = URL(string: u) {
                return url
            }
        }
        throw PanDLError.noDirectURL(message: "download page http=\(resp.status)")
    }

    /// 取单个文件的下载直链（_lz_file_url 的移植）
    private func fileURL(host: String, fileId: String, pwd: String = "") async throws -> URL {
        let (_, page) = try await getHTML("\(host)/\(fileId)", referer: host + "/")
        // v12：单文件提取码页没有 iframe，带提取码走 downprocess 取 {dom}/file/{url}
        if Self.isSinglePwdPage(page) {
            if pwd.isEmpty {
                throw PanDLError.needsPasscode(message: nil)
            }
            let (_, dl) = try await pwdDownprocess(host: host, sid: fileId, text: page, pwd: pwd)
            return try await dlFinal(dl, referer: "\(host)/\(fileId)")
        }
        guard let iframeSrc = Regex.first(#"<iframe[^>]*src="([^"]+)""#, in: page) else {
            throw PanDLError.noDirectURL(message: "文件页没有 iframe")
        }
        let (_, iframePage) = try await getHTML(host + iframeSrc, referer: "\(host)/\(fileId)")
        let ajaxdata = Regex.first(#"var\s+ajaxdata\s*=\s*'([^']*)'"#, in: iframePage)
        let wpSign = Regex.first(#"var\s+wp_sign\s*=\s*'([^']*)'"#, in: iframePage)
        let kdns = Regex.first(#"var\s+kdns\s*=\s*(\d+)"#, in: iframePage) ?? "0"
        var d1 = Regex.first(#"var\s+domain1\s*=\s*'([^']*)'"#, in: iframePage)
        let d2 = Regex.first(#"var\s+domain2\s*=\s*'([^']*)'"#, in: iframePage)
        guard let ajaxdata = ajaxdata, !ajaxdata.isEmpty,
              let wpSign = wpSign, !wpSign.isEmpty else {
            throw PanDLError.noDirectURL(message: "iframe 页参数缺失")
        }
        if (d1 ?? "").isEmpty && (d2 ?? "").isEmpty {
            if let ajaxPath = Regex.first(#"url\s*:\s*'(/ajaxfiles\.php\?file=\d+)'"#, in: iframePage) {
                d1 = host + ajaxPath
            }
        }
        var lastError = "全部域名失败"
        for domain in [d1, d2].compactMap({ $0 }).filter({ !$0.isEmpty }) {
            guard let ajaxURL = URL(string: domain) else { continue }
            let form: [String: String] = [
                "action": "downprocess", "websignkey": ajaxdata, "signs": ajaxdata,
                "sign": wpSign, "websign": "", "kd": kdns, "ves": "1",
            ]
            let headers: [String: String] = [
                "Referer": "\(host)/\(fileId)",
                "Origin": host,
                "X-Requested-With": "XMLHttpRequest",
                "Accept": "application/json, text/javascript, */*; q=0.01",
            ]
            guard let resp = try? await http.postForm(url: ajaxURL, form: form, headers: headers),
                  let json = resp.jsonObject else {
                lastError = "downprocess 请求失败"
                continue
            }
            guard jsonString(json["zt"]) == "1" else {
                lastError = String(describing: json).prefix(200).description
                continue
            }
            let dom = jsonString(json["dom"])
            let urlPart = jsonString(json["url"])
            guard !dom.isEmpty, !urlPart.isEmpty else {
                lastError = "downprocess 未返回 dom/url"
                continue
            }
            let dl = dom.hasSuffix("/") ? dom + "file/" + urlPart.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : dom + "/file/" + urlPart.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            do {
                return try await dlFinal(dl, referer: "\(host)/\(fileId)")
            } catch {
                lastError = error.localizedDescription
                continue
            }
        }
        throw PanDLError.noDirectURL(message: lastError)
    }

    /// _lz_true_size 的移植：Range 0-0 读 Content-Range，再 HEAD 读 Content-Length
    func trueSize(for url: URL, headers: [String: String] = [:]) async -> Int64 {
        await HTTPClient.probeSize(url: url, headers: headers).size
    }

    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String]) {
        let host = file.context["host"] ?? ""
        let fid = file.context["fid"] ?? ""
        guard !host.isEmpty, !fid.isEmpty else {
            throw PanDLError.noDirectURL(message: "缺少蓝奏文件信息")
        }
        let url = try await fileURL(host: host, fileId: fid, pwd: file.context["pwd"] ?? "")
        return (url, ["User-Agent": Self.ua, "Referer": "\(host)/\(fid)"])
    }
}
