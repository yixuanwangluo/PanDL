import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - HTTP response

struct HTTPResponse {
    let data: Data
    let status: Int
    let headers: [String: String]

    var text: String { String(data: data, encoding: .utf8) ?? "" }

    var jsonObject: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func header(_ name: String) -> String? {
        for (k, v) in headers where k.lowercased() == name.lowercased() { return v }
        return nil
    }
}

// MARK: - No-redirect delegate

/// 让 URLSession 不自动跟随 302，调用方自己读 Location 头
/// （蓝奏 /file/ 与小飞机 redirect 都要拿 302 的 Location，而不是把文件下下来）
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - HTTP client

/// 一个引擎对应一个 HTTPClient 实例：同一个实例的请求共享 cookie 与连接。
/// 蓝奏的 acw 挑战绑在连接上，所以取链的几次请求必须走同一个 session。
final class HTTPClient {
    let session: URLSession
    let noRedirectSession: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        self.session = URLSession(configuration: config)

        let noRedirectConfig = URLSessionConfiguration.default
        noRedirectConfig.timeoutIntervalForRequest = 25
        noRedirectConfig.timeoutIntervalForResource = 120
        noRedirectConfig.httpShouldSetCookies = true
        noRedirectConfig.httpCookieAcceptPolicy = .always
        self.noRedirectSession = URLSession(configuration: noRedirectConfig,
                                            delegate: NoRedirectDelegate(),
                                            delegateQueue: nil)
    }

    // MARK: cookie

    func setCookie(name: String, value: String, domain: String, path: String = "/") {
        let props: [HTTPCookiePropertyKey: Any] = [
            .domain: domain,
            .path: path,
            .name: name,
            .value: value,
        ]
        if let cookie = HTTPCookie(properties: props) {
            session.configuration.httpCookieStorage?.setCookie(cookie)
            noRedirectSession.configuration.httpCookieStorage?.setCookie(cookie)
        }
    }

    // MARK: requests

    private func makeRequest(url: URL, method: String, headers: [String: String],
                             body: Data?) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        return req
    }

    private func perform(_ request: URLRequest, in session: URLSession) async throws -> HTTPResponse {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PanDLError.network(message: "无 HTTP 响应")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers["\(k)"] = "\(v)"
        }
        return HTTPResponse(data: data, status: http.statusCode, headers: headers)
    }

    func get(url: URL, headers: [String: String] = [:]) async throws -> HTTPResponse {
        try await perform(makeRequest(url: url, method: "GET", headers: headers, body: nil),
                          in: session)
    }

    func getNoRedirect(url: URL, headers: [String: String] = [:]) async throws -> HTTPResponse {
        try await perform(makeRequest(url: url, method: "GET", headers: headers, body: nil),
                          in: noRedirectSession)
    }

    /// POST 且不带 body（小飞机列文件口就是这样：参数全在 query 里）
    func post(url: URL, headers: [String: String] = [:]) async throws -> HTTPResponse {
        try await perform(makeRequest(url: url, method: "POST", headers: headers, body: nil),
                          in: session)
    }

    func postJSON(url: URL, json: [String: Any], headers: [String: String] = [:]) async throws -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/json; charset=utf-8"
        let body = try JSONSerialization.data(withJSONObject: json)
        return try await perform(makeRequest(url: url, method: "POST", headers: h, body: body),
                                 in: session)
    }

    /// application/x-www-form-urlencoded
    func postForm(url: URL, form: [String: String], headers: [String: String] = [:]) async throws -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/x-www-form-urlencoded"
        var components = URLComponents()
        components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = (components.percentEncodedQuery ?? "").data(using: .utf8)
        return try await perform(makeRequest(url: url, method: "POST", headers: h, body: body),
                                 in: session)
    }

    func postFormNoRedirect(url: URL, form: [String: String], headers: [String: String] = [:]) async throws -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/x-www-form-urlencoded"
        var components = URLComponents()
        components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = (components.percentEncodedQuery ?? "").data(using: .utf8)
        return try await perform(makeRequest(url: url, method: "POST", headers: h, body: body),
                                 in: noRedirectSession)
    }

    func head(url: URL, headers: [String: String] = [:]) async throws -> HTTPResponse {
        try await perform(makeRequest(url: url, method: "HEAD", headers: headers, body: nil),
                          in: session)
    }

    // MARK: true size probe (蓝奏 _lz_true_size 的通用版)

    /// 先 Range 0-0 读 Content-Range 总数，再 HEAD 读 Content-Length。
    /// 返回 (真实大小, 是否支持 Range)。大小拿不到时返回 (0, false)。
    static func probeSize(url: URL, headers: [String: String] = [:]) async -> (size: Int64, rangeSupported: Bool) {
        let client = HTTPClient()
        var h = headers
        h["Range"] = "bytes=0-0"
        if let resp = try? await client.get(url: url, headers: h) {
            if resp.status == 206, let cr = resp.header("Content-Range") {
                // "bytes 0-0/4295814"
                if let total = Regex.first(#"/(\d+)\s*$"#, in: cr), let n = Int64(total), n > 0 {
                    return (n, true)
                }
            }
            if resp.status == 200, let cl = resp.header("Content-Length"),
               let n = Int64(cl), n > 0 {
                return (n, false)
            }
        }
        if let resp = try? await client.head(url: url, headers: headers),
           let cl = resp.header("Content-Length"), let n = Int64(cl), n > 0 {
            return (n, false)
        }
        return (0, false)
    }
}

// MARK: - URL building helpers

enum URLHelper {
    /// 拼 GET 查询串（自动 percent-encode）
    static func url(_ base: String, query: [String: String]) -> URL? {
        var components = URLComponents(string: base)
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components?.url
    }
}
