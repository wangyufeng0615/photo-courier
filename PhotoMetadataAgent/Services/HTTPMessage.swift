import Foundation

struct HTTPRequest: Equatable, Sendable {
    var method: String
    var target: String
    var version: String
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var path: String {
        guard let components = URLComponents(string: target) else { return target }
        return components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
    }
}

/// How a file response ended: how many body bytes went out and why sending stopped.
/// Only `.completed` with every byte sent means the agent received the whole file.
struct HTTPFileTransferOutcome: Equatable, Sendable {
    enum Reason: String, Sendable {
        case completed
        case notStarted = "not_started"
        case sendFailed = "send_failed"
        case readFailed = "read_failed"
        case shortRead = "short_read"
        case timedOut = "timed_out"
        case connectionClosed = "connection_closed"
    }

    var bytesSent: Int
    var expectedBytes: Int
    var reason: Reason

    var isComplete: Bool { reason == .completed && bytesSent == expectedBytes }

    static func notStarted(expectedBytes: Int) -> Self {
        Self(bytesSent: 0, expectedBytes: expectedBytes, reason: .notStarted)
    }
}

enum HTTPResponseBody: @unchecked Sendable {
    case data(Data)
    case file(url: URL, byteCount: Int, onComplete: @Sendable (HTTPFileTransferOutcome) -> Void)

    var byteCount: Int {
        switch self {
        case .data(let data): data.count
        case .file(_, let byteCount, _): byteCount
        }
    }

    func completeIfNeeded() {
        if case .file(_, let byteCount, let onComplete) = self {
            onComplete(.notStarted(expectedBytes: byteCount))
        }
    }
}

struct HTTPResponse: @unchecked Sendable {
    var status: Int
    var headers: [String: String]
    var body: HTTPResponseBody

    init(
        status: Int,
        headers: [String: String] = [:],
        body: HTTPResponseBody = .data(Data())
    ) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func json<T: Encodable>(
        _ value: T,
        status: Int = 200,
        headers: [String: String] = [:]
    ) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            var responseHeaders = headers
            responseHeaders["Content-Type"] = "application/json; charset=utf-8"
            return HTTPResponse(
                status: status,
                headers: responseHeaders,
                body: .data(try encoder.encode(value))
            )
        } catch {
            return HTTPResponse(
                status: 500,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: .data(Data("{\"error\":{\"code\":\"encoding_failed\",\"message\":\"Response encoding failed.\"}}".utf8))
            )
        }
    }

    static func text(
        _ value: String,
        contentType: String,
        status: Int = 200
    ) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: ["Content-Type": contentType],
            body: .data(Data(value.utf8))
        )
    }
}

struct BridgeRequestContext: Equatable, Sendable {
    var remoteAddress: String
    var localAddress: String?
    var localPort: UInt16
    var localHostNames: [String] = []
    var allowsBonjourHostNames = false
}

struct BridgeAuthorizedClient: Equatable, Sendable {
    var identifier: UUID
    var displayName: String
    var remoteAddress: String
    var scopes: Set<BridgeAccessScope>
    var dateWindow: BridgeDateWindow = .allAllowed
    var earliestAllowedDate: Date? = nil
}

struct BridgeDownloadResource: @unchecked Sendable {
    var fileURL: URL
    var byteCount: Int
    var contentType: String
    var downloadFilename: String
    var onComplete: @Sendable (HTTPFileTransferOutcome) -> Void = { _ in }
}

struct BridgeAPIProblem: LocalizedError, Equatable, Sendable {
    var status: Int
    var code: String
    var message: String

    var errorDescription: String? { message }
}
