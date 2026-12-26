import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Downloader（多线程分片下载，dl_engine 的 Swift 版）
//
// 设计：
//   * 先用 Range 0-0 探真实大小与是否支持 Range（HTTPClient.probeSize，
//     即蓝奏 _lz_true_size 的逻辑；蓝奏列表大小是四舍五入的显示值，
//     按它分片/校验必然失败，必须用真实大小）
//   * 支持 Range → 按线程数并行下载，每段一个 Range 请求，写到最终文件的对应偏移
//     （直接写最终文件，不用 .part 临时文件 + 改名——安卓版已证实改名在某些目录会失败）
//   * 不支持 Range → 单次下载到临时文件再移过去（流式写盘，不占内存）
//   * 每段失败重试 3 次；单段 75 秒无响应即超时（防永远卡住）；最后校验文件大小
//   * 进度用 AsyncThrowingStream 回传，失败时删掉未完成的文件

struct DownloadProgress: Sendable {
    let done: Int64
    let total: Int64
    let speed: Double // bytes/sec
}

enum DownloadError: Error, LocalizedError {
    case network(message: String?)
    case httpStatus(Int)
    case rangeNotSupported
    case stalled
    case sizeMismatch(got: Int64, expected: Int64)
    case io(message: String?)

    var errorDescription: String? {
        switch self {
        case .network(let m): return m ?? "网络请求失败"
        case .httpStatus(let code): return "HTTP \(code)"
        case .rangeNotSupported: return "服务端不支持分片下载"
        case .stalled: return "下载超时（75 秒无响应）"
        case .sizeMismatch(let got, let expected):
            return "文件大小不符（\(formatBytes(got)) / \(formatBytes(expected))）"
        case .io(let m): return m ?? "文件写入失败"
        }
    }
}

/// 串行写文件的 actor（多线程同时写不同偏移，必须串行化 FileHandle 操作）
actor FileWriter {
    private let handle: FileHandle

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw DownloadError.io(message: "无法创建文件")
        }
        do {
            self.handle = try FileHandle(forWritingTo: url)
        } catch {
            throw DownloadError.io(message: "无法打开文件：\(error.localizedDescription)")
        }
    }

    func write(_ data: Data, at offset: UInt64) throws {
        try handle.seek(toOffset: offset)
        handle.write(data)
    }

    func close() {
        try? handle.close()
    }
}

/// 进度统计（串行化 done 计数，并节流上报）
actor ProgressTracker {
    private(set) var done: Int64 = 0
    let total: Int64
    private let start = Date()
    private var lastReport = Date.distantPast

    init(total: Int64) { self.total = total }

    /// 累加字节数；达到节流间隔（0.25 秒）或完成时返回一条上报，否则返回 nil
    func add(_ bytes: Int64) -> DownloadProgress? {
        done += bytes
        let now = Date()
        guard now.timeIntervalSince(lastReport) >= 0.25 || done >= total else { return nil }
        lastReport = now
        let elapsed = max(now.timeIntervalSince(start), 0.001)
        return DownloadProgress(done: done, total: total, speed: Double(done) / elapsed)
    }

    func final() -> DownloadProgress {
        let now = Date()
        let elapsed = max(now.timeIntervalSince(start), 0.001)
        return DownloadProgress(done: done, total: total, speed: Double(done) / elapsed)
    }
}

final class Downloader: Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
    }

    /// 下载一个文件。返回进度流；流结束时 done == total 即完成，抛错即失败。
    /// 失败时（包括取消）会删掉未完成的目标文件。
    func download(url: URL, headers: [String: String], destination: URL,
                  expectedSize: Int64, threads: Int, segmentSize: Int)
        -> AsyncThrowingStream<DownloadProgress, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let finalSize = try await self.runDownload(
                        url: url, headers: headers, destination: destination,
                        expectedSize: expectedSize, threads: threads, segmentSize: segmentSize) { report in
                            continuation.yield(report)
                        }
                    continuation.yield(DownloadProgress(done: finalSize, total: finalSize, speed: 0))
                    continuation.finish()
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: main

    private func runDownload(url: URL, headers: [String: String], destination: URL,
                             expectedSize: Int64, threads: Int, segmentSize: Int,
                             progress: @Sendable @escaping (DownloadProgress) -> Void) async throws -> Int64 {
        let (probedSize, rangeSupported) = await HTTPClient.probeSize(url: url, headers: headers)
        let total = probedSize > 0 ? probedSize : expectedSize

        if rangeSupported, total > 0 {
            return try await downloadParallel(url: url, headers: headers, destination: destination,
                                              total: total, threads: max(1, threads),
                                              segmentSize: segmentSize, progress: progress)
        } else {
            return try await downloadSingle(url: url, headers: headers, destination: destination,
                                            expectedSize: total, progress: progress)
        }
    }

    // MARK: parallel

    private func downloadParallel(url: URL, headers: [String: String], destination: URL,
                                  total: Int64, threads: Int, segmentSize: Int,
                                  progress: @Sendable @escaping (DownloadProgress) -> Void) async throws -> Int64 {
        // 分段：段大小至少为设定值，同时段数不超过 4096
        let segSize = max(segmentSize, Int((total + 4095) / 4096))
        var segments: [Range<Int64>] = []
        var start: Int64 = 0
        while start < total {
            let end = min(start + Int64(segSize), total)
            segments.append(start..<end)
            start = end
        }

        let writer = try FileWriter(url: destination)
        let tracker = ProgressTracker(total: total)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                var inFlight = 0
                while nextIndex < segments.count {
                    if inFlight < threads {
                        let range = segments[nextIndex]
                        nextIndex += 1
                        inFlight += 1
                        group.addTask {
                            try await self.downloadSegment(url: url, headers: headers, range: range,
                                                           writer: writer, tracker: tracker,
                                                           progress: progress)
                        }
                    } else {
                        try await group.next()
                        inFlight -= 1
                    }
                }
                try await group.waitForAll()
            }
            progress(await tracker.final())
        } catch {
            await writer.close()
            throw error
        }
        await writer.close()

        // 校验最终大小
        let got = fileSize(at: destination)
        guard got == total else {
            throw DownloadError.sizeMismatch(got: got, expected: total)
        }
        return got
    }

    private func downloadSegment(url: URL, headers: [String: String], range: Range<Int64>,
                                 writer: FileWriter, tracker: ProgressTracker,
                                 progress: @Sendable @escaping (DownloadProgress) -> Void) async throws {
        var lastError: Error = DownloadError.network(message: "分片下载失败")
        for attempt in 0..<4 {
            do {
                let data = try await fetchRange(url: url, headers: headers, range: range)
                try await writer.write(data, at: UInt64(range.lowerBound))
                if let report = await tracker.add(Int64(data.count)) {
                    progress(report)
                }
                return
            } catch {
                lastError = error
                if error is CancellationError { throw error }
                if let downloadError = error as? DownloadError,
                   case .rangeNotSupported = downloadError {
                    throw error
                }
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 500_000_000 * UInt64(attempt + 1))
                }
            }
        }
        throw lastError
    }

    /// 取一段 Range，75 秒无响应即超时（防连接卡死）
    private func fetchRange(url: URL, headers: [String: String], range: Range<Int64>) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let (data, response) = try await self.session.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    throw DownloadError.rangeNotSupported
                }
                return data
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 75_000_000_000)
                throw DownloadError.stalled
            }
            guard let data = try await group.next() else {
                throw DownloadError.network(message: "分片下载失败")
            }
            group.cancelAll()
            return data
        }
    }

    // MARK: single (no Range support)

    private func downloadSingle(url: URL, headers: [String: String], destination: URL,
                                expectedSize: Int64,
                                progress: @Sendable @escaping (DownloadProgress) -> Void) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        progress(DownloadProgress(done: 0, total: expectedSize, speed: 0))
        // 流式下到临时文件再移过去（不占内存）
        let (tempURL, response) = try await session.download(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw DownloadError.httpStatus(http.statusCode)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)
        let got = fileSize(at: destination)
        if expectedSize > 0, got != expectedSize {
            throw DownloadError.sizeMismatch(got: got, expected: expectedSize)
        }
        progress(DownloadProgress(done: got, total: max(got, expectedSize), speed: 0))
        return got
    }

    // MARK: helpers

    private func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path))
            .flatMap { ($0[.size] as? NSNumber)?.int64Value } ?? 0
    }
}
