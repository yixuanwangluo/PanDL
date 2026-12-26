import Foundation

// MARK: - Drive protocol

/// 五个盘共用的接口。listFiles 列出分享里的文件；directURL 取单个文件的 CDN 直链 + 下载请求头。
protocol ShareDrive: AnyObject {
    var platform: Platform { get }

    /// 列出分享里的文件。passcode 为空且分享需要提取码时抛 PanDLError.needsPasscode。
    func listFiles(shareURL: String, passcode: String) async throws -> [ShareFile]

    /// 取单个文件的直链与下载请求头。
    /// 夸克/UC 在这里会先重新列一遍分享，刷新 share_fid_token（token 与匿名会话绑定，
    /// 旧 token 取链必 403 code 41020；这是安卓版证实过的关键修复）。
    func directURL(for file: ShareFile) async throws -> (url: URL, headers: [String: String])
}

// MARK: - Shared constants

/// 夸克/UC 共用的 PC 端 UA（聚合源 PC_UA）
let kPCUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"

/// 夸克游客 UA（quark_dl.py GUEST_UA）
let kGuestUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

/// 当前毫秒时间戳（UC/夸克 token 口的 __t 参数）
func currentMillis() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}

// MARK: - JSON helpers

/// 从 JSON dict 里安全取子 dict
func jsonDict(_ value: Any?) -> [String: Any]? {
    value as? [String: Any]
}

/// 从 JSON dict 里安全取数组
func jsonArray(_ value: Any?) -> [[String: Any]] {
    (value as? [[String: Any]]) ?? []
}

func jsonString(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return ""
}

func jsonInt(_ value: Any?) -> Int64 {
    if let n = value as? NSNumber { return n.int64Value }
    if let s = value as? String { return Int64(s) ?? 0 }
    return 0
}
