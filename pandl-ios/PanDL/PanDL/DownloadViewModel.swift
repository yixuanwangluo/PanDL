import Foundation
import SwiftUI
import UIKit

// MARK: - Download state

enum DownloadState: Equatable {
    case idle
    case downloading(done: Int64, total: Int64, speed: Double)
    case done(Int64)
    case failed(String)

    var progress: Double {
        switch self {
        case .downloading(let done, let total, _):
            guard total > 0 else { return 0 }
            return min(1, Double(done) / Double(total))
        case .done: return 1
        default: return 0
        }
    }

    var statusText: String {
        switch self {
        case .idle: return "未下载"
        case .downloading(let done, let total, let speed):
            if total > 0 {
                return "\(formatBytes(done)) / \(formatBytes(total)) · \(formatSpeed(speed))"
            }
            return "\(formatBytes(done)) · \(formatSpeed(speed))"
        case .done(let size): return "下载完成 · \(formatBytes(size))"
        case .failed(let msg): return "失败：\(msg)"
        }
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

// MARK: - View model

@MainActor
final class DownloadViewModel: ObservableObject {
    @Published var shareLink: String = ""
    @Published var passcode: String = ""
    @Published var needsPasscode: Bool = false
    @Published var isParsing: Bool = false
    @Published var statusMessage: String = ""
    @Published var files: [ShareFile] = []
    @Published var downloads: [String: DownloadState] = [:]
    @Published var isDownloadingAll: Bool = false
    @Published var showSettings: Bool = false

    /// 0 = 自动（按平台默认）；否则为线程数
    @Published var threads: Int = 0
    /// 分片大小（KB）
    @Published var chunkSizeKB: Int = 128

    private var drive: (any ShareDrive)?
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private let downloader = Downloader()

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    var documentsPathText: String {
        documentsURL.path
    }

    // MARK: parse

    func parse() {
        let raw = shareLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = extractFirstURL(from: raw), !link.isEmpty else {
            if raw.isEmpty {
                statusMessage = "请先粘贴一个分享链接"
            } else {
                statusMessage = "没在输入框里找到链接：请确认粘贴的是完整的分享链接（要带 https://）"
            }
            return
        }
        guard let platform = Platform.detect(from: link) else {
            statusMessage = "不支持的链接（仅支持夸克 / UC / 蓝奏 / 小飞机 / 光鸭分享）"
            return
        }
        // 粘贴文本里自带提取码（“提取码：1234”）时自动用上，不用再手动填
        if passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let autoCode = extractPasscode(from: raw) {
            passcode = autoCode
        }
        let drive: any ShareDrive
        switch platform {
        case .quark: drive = QuarkDrive()
        case .uc: drive = UCDrive()
        case .lanzou: drive = LanzouDrive()
        case .feijipan: drive = FeijipanDrive()
        case .guangya: drive = GuangyaDrive()
        }
        self.drive = drive
        isParsing = true
        needsPasscode = false
        statusMessage = "正在解析\(platform.displayName)分享…"
        files = []
        downloads = [:]

        Task { [weak self] in
            guard let self else { return }
            do {
                let list = try await drive.listFiles(shareURL: link, passcode: self.passcode)
                self.isParsing = false
                self.files = list
                if list.isEmpty {
                    self.statusMessage = "分享里没有文件"
                } else {
                    let folders = list.filter { $0.isDir }.count
                    let regular = list.count - folders
                    self.statusMessage = "共 \(regular) 个文件" + (folders > 0 ? "（另有 \(folders) 个文件夹）" : "")
                }
            } catch let error as PanDLError {
                self.isParsing = false
                if case .needsPasscode(let message) = error {
                    self.needsPasscode = true
                    self.statusMessage = message ?? "这个分享需要提取码，请在下方输入后重新解析"
                } else {
                    self.statusMessage = error.localizedDescription
                }
            } catch {
                self.isParsing = false
                self.statusMessage = "解析失败：\(error.localizedDescription)"
            }
        }
    }

    /// 蓝奏文件夹条目：点开子目录链接重新解析
    func openFolder(_ file: ShareFile) {
        guard let folderURL = file.context["folderURL"] else { return }
        shareLink = folderURL
        passcode = ""
        needsPasscode = false
        parse()
    }

    // MARK: download

    func download(_ file: ShareFile) {
        guard let drive else { return }
        guard downloads[file.id]?.isDownloading != true else { return }
        let threads = self.threads == 0 ? file.platform.defaultThreads : self.threads
        let segmentSize = max(64, chunkSizeKB) * 1024
        downloads[file.id] = .downloading(done: 0, total: file.size, speed: 0)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let (url, headers) = try await drive.directURL(for: file)
                let destination = uniqueDestinationURL(in: self.documentsURL, name: file.name)
                let stream = self.downloader.download(url: url, headers: headers,
                                                      destination: destination,
                                                      expectedSize: file.size,
                                                      threads: threads,
                                                      segmentSize: segmentSize)
                var finalSize: Int64 = 0
                for try await progress in stream {
                    self.downloads[file.id] = .downloading(done: progress.done,
                                                           total: progress.total,
                                                           speed: progress.speed)
                    finalSize = progress.done
                }
                self.downloads[file.id] = .done(finalSize)
            } catch is CancellationError {
                self.downloads[file.id] = .failed("已取消")
            } catch {
                self.downloads[file.id] = .failed(error.localizedDescription)
            }
        }
        downloadTasks[file.id] = task
    }

    func cancelDownload(_ file: ShareFile) {
        downloadTasks[file.id]?.cancel()
        downloadTasks[file.id] = nil
        if downloads[file.id]?.isDownloading == true {
            downloads[file.id] = .failed("已取消")
        }
    }

    func downloadAll() {
        let targets = files.filter { !$0.isDir && downloads[$0.id]?.isDownloading != true }
        guard !targets.isEmpty else { return }
        isDownloadingAll = true
        Task { [weak self] in
            guard let self else { return }
            for file in targets {
                self.download(file)
                // 等这一个完成（或失败/取消）再下下一个
                while self.downloads[file.id]?.isDownloading == true {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                if Task.isCancelled { break }
            }
            self.isDownloadingAll = false
        }
    }

    // MARK: helpers

    func pasteFromClipboard() {
        let pb = UIPasteboard.general
        if let text = pb.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            shareLink = text
            statusMessage = ""
            return
        }
        if let url = pb.url {
            shareLink = url.absoluteString
            statusMessage = ""
            return
        }
        // 剪贴板读不到：可能是系统粘贴权限被拒了。让用户直接长按输入框粘贴。
        statusMessage = "没读到剪贴板内容：请点一下上面的输入框，长按选“粘贴”"
    }

    func state(for file: ShareFile) -> DownloadState {
        downloads[file.id] ?? .idle
    }
}
