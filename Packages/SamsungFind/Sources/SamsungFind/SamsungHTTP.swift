import Foundation

struct HTTPRequest {
    var method = "GET"
    var url: String
    var headers: [String: String] = [:]
    var body: Data?
}

struct HTTPResponse {
    let status: Int
    let body: Data
}

/// The one way this package reaches the network, so that the protocol on top of it can be tested
/// without Samsung.
protocol SamsungHTTP: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// Keeps nothing (no cookies, no cache) and follows no redirect: tokens travel in these query
/// strings and bodies, and nothing here is meant to be redirected.
final class URLSessionHTTP: NSObject, SamsungHTTP, URLSessionTaskDelegate {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let url = URL(string: request.url) else { throw URLError(.badURL) }
        var outgoing = URLRequest(url: url)
        outgoing.httpMethod = request.method
        outgoing.httpBody = request.body
        for (name, value) in request.headers {
            outgoing.setValue(value, forHTTPHeaderField: name)
        }
        let (body, response) = try await session.data(for: outgoing, delegate: self)
        return HTTPResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
    }

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest) async -> URLRequest?
    {
        nil
    }
}

/// `a=1&b=2`, for a query string or a form body.
func formEncoded(_ fields: [(String, String)]) -> String {
    fields.map { percentEncoded($0.0) + "=" + percentEncoded($0.1) }.joined(separator: "&")
}

func percentEncoded(_ text: String) -> String {
    let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
}
