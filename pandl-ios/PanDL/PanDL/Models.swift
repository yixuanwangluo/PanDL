import Foundation

// MARK: - Platform

enum Platform: String, CaseIterable {
    case quark
    case uc
    case lanzou
    case feijipan
    case guangya

    var displayName: String {
        switch self {
        case .quark: return "夸克"
        case .uc: return "UC"
        case .lanzou: return "蓝奏"
        case .feijipan: return "小飞机"
        case .guangya: return "光鸭"
        }
    }

    /// 默认下载线程数（与安卓版一致）
    var defaultThreads: Int {
        switch self {
        case .quark: return 8
        case .uc: return 16
        case .lanzou: return 8
        case .feijipan: return 8
        case .guangya: return 8
        }
    }

    /// 从粘贴文本里识别是哪个盘
    static func detect(from text: String) -> Platform? {
        let lower = text.lowercased()
        if lower.contains("pan.quark.cn") { return .quark }
        if lower.contains("drive.uc.cn") { return .uc }
        if lower.range(of: #"https?://([a-z0-9.\-]*(?:lanz[a-z]+|lanrar[a-z]*)\.(?:com|net|org|cn))/"#,
                       options: .regularExpression) != nil { return .lanzou }
        if lower.contains("feijipan.com") { return .feijipan }
        if lower.contains("guangyapan.com") { return .guangya }
        return nil
    }
}

// MARK: - ShareFile

struct ShareFile: Identifiable, Hashable {
    /// 唯一 id：平台 + fid（蓝奏文件夹用完整链接）
    let id: String
    let name: String
    /// 字节数；0 表示未知（蓝奏列表给的是四舍五入的显示值，下载时会以真实大小为准）
    let size: Int64
    let platform: Platform
    /// 是否文件夹（目前只有蓝奏的文件夹分享会返回文件夹条目）
    let isDir: Bool
    /// 各引擎自己要用的值：fid / fidToken / pwdId / stoken / host / shareId / linkId / uuid / token / folderURL …
    let context: [String: String]

    init(id: String, name: String, size: Int64, platform: Platform,
         isDir: Bool = false, context: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.size = size
        self.platform = platform
        self.isDir = isDir
        self.context = context
    }

    var sizeText: String {
        if isDir { return "文件夹" }
        if size <= 0 { return "未知大小" }
        return formatBytes(size)
    }
}

// MARK: - Errors

enum PanDLError: Error, LocalizedError {
    case unsupportedLink
    case needsPasscode(message: String?)
    case wrongPasscode
    case shareExpired(message: String?)
    case network(message: String?)
    case invalidResponse(message: String?)
    case noDirectURL(message: String?)
    case fileTooLarge(message: String?)

    var errorDescription: String? {
        switch self {
        case .unsupportedLink:
            return "不支持的链接（仅支持夸克 / UC / 蓝奏 / 小飞机 / 光鸭分享）"
        case .needsPasscode(let m):
            return m ?? "这个分享需要提取码"
        case .wrongPasscode:
            return "提取码不正确"
        case .shareExpired(let m):
            return m ?? "分享已失效"
        case .network(let m):
            return m ?? "网络请求失败"
        case .invalidResponse(let m):
            return m ?? "服务端返回异常"
        case .noDirectURL(let m):
            return m ?? "直链获取失败"
        case .fileTooLarge(let m):
            return m ?? "文件超过免登录下载上限"
        }
    }
}

// MARK: - Regex helper

enum Regex {
    /// 返回第一个匹配的第 1 个捕获组
    static func first(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return nil }
        return String(text[swiftRange])
    }

    /// 返回所有匹配的第 1 个捕获组
    static func all(_ pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var out: [String] = []
        for m in re.matches(in: text, range: range) where m.numberOfRanges > 1 {
            let r = m.range(at: 1)
            if r.location != NSNotFound, let swiftRange = Range(r, in: text) {
                out.append(String(text[swiftRange]))
            }
        }
        return out
    }

    /// 返回所有匹配的全部捕获组（每组一个数组，第 0 项是整个匹配）
    static func allGroups(_ pattern: String, in text: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var out: [[String]] = []
        for m in re.matches(in: text, range: range) {
            var groups: [String] = []
            for i in 0..<m.numberOfRanges {
                let r = m.range(at: i)
                if r.location != NSNotFound, let swiftRange = Range(r, in: text) {
                    groups.append(String(text[swiftRange]))
                } else {
                    groups.append("")
                }
            }
            out.append(groups)
        }
        return out
    }
}

// MARK: - Formatting / file helpers

func formatBytes(_ n: Int64) -> String {
    if n < 1024 { return "\(n) B" }
    let units = ["KB", "MB", "GB", "TB"]
    var value = Double(n)
    var idx = -1
    while value >= 1024 && idx < units.count - 1 {
        value /= 1024
        idx += 1
    }
    return String(format: "%.1f %@", value, units[idx])
}

func formatSpeed(_ bytesPerSecond: Double) -> String {
    if bytesPerSecond <= 0 { return "0 B/s" }
    return formatBytes(Int64(bytesPerSecond)) + "/s"
}

/// 蓝奏列表里的 "12.5 MB" / "512K" / "4.1 M" / 12345 → 字节数；解析不出回 0
func parseDisplaySize(_ value: Any?) -> Int64 {
    if let n = value as? Int { return Int64(n) }
    if let n = value as? Int64 { return n }
    if let n = value as? Double { return Int64(n) }
    guard let raw = value as? String else { return 0 }
    let s = raw.trimmingCharacters(in: .whitespaces).uppercased().replacingOccurrences(of: " ", with: "")
    guard !s.isEmpty else { return 0 }
    guard let groups = Regex.allGroups(#"^([0-9.]+)([KMGT]?I?B?)$"#, in: s).first, groups.count >= 3 else {
        return Int64(Double(s) ?? 0)
    }
    let num = Double(groups[1]) ?? 0
    let mult: Double
    switch groups[2] {
    case "", "B": mult = 1
    case "K", "KB", "KIB": mult = 1024
    case "M", "MB", "MIB": mult = 1024 * 1024
    case "G", "GB", "GIB": mult = 1024 * 1024 * 1024
    case "T", "TB": mult = 1024 * 1024 * 1024 * 1024
    default: mult = 1
    }
    return Int64(num * mult)
}

/// 清理文件名里的非法字符（与安卓版 safe_name 一致）
func safeFileName(_ name: String) -> String {
    var n = name.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
    for ch in ["<", ">", ":", "\"", "/", "\\", "|", "?", "*"] {
        n = n.replacingOccurrences(of: ch, with: "_")
    }
    n = n.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return n.isEmpty ? "unnamed" : n
}

/// 在目录里找一个不重名的目标路径：已存在就用 "名字 (1).ext"、"(2).ext"……
func uniqueDestinationURL(in directory: URL, name: String) -> URL {
    let clean = safeFileName(name)
    let fm = FileManager.default
    var url = directory.appendingPathComponent(clean)
    if !fm.fileExists(atPath: url.path) { return url }
    let base = (clean as NSString).deletingPathExtension
    let ext = (clean as NSString).pathExtension
    var i = 1
    while true {
        let candidate = ext.isEmpty
            ? "\(base) (\(i))"
            : "\(base) (\(i)).\(ext)"
        url = directory.appendingPathComponent(candidate)
        if !fm.fileExists(atPath: url.path) { return url }
        i += 1
    }
}

/// 从粘贴文本里提取提取码（“提取码：1234”、“提取码 1234”、“pwd=1234”这种）
func extractPasscode(from text: String) -> String? {
    if let code = Regex.first(#"提取码[：:\s]*([A-Za-z0-9]{4,})"#, in: text) {
        return code
    }
    if let code = Regex.first(#"[?&]pwd=([^&#\s]+)"#, in: text) {
        return code
    }
    return nil
}

/// 从粘贴文本里提取第一个 http(s) 链接；没带 https:// 的裸域名也认，自动补上。
func extractFirstURL(from text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    // 分享链接都带 http(s) 前缀，正则即可（NSDataDetector 只在 Apple 平台有，Linux 上无法编译）
    // 注意：Regex.first 取的是第 1 个捕获组，所以整个 URL 要包在括号里，否则永远返回 nil
    if let url = Regex.first(#"(https?://[^\s\"'<>]+)"#, in: trimmed) {
        return url
    }
    // 裸域名：pan.quark.cn/s/xxx、drive.uc.cn/s/xxx、xx.lanzou.com/xxx、feijipan.com/s/xxx、guangyapan.com/s/xxx
    if let bare = Regex.first(#"((?:pan\.quark\.cn|drive\.uc\.cn|[a-z0-9.\-]*(?:lanz[a-z]+|lanrar[a-z]*)\.(?:com|net|org|cn)|feijipan\.com|guangyapan\.com)/[^\s\"'<>]+)"#, in: trimmed) {
        return "https://" + bare
    }
    return nil
}
