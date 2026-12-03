import Foundation

struct HTTPRequestParser: Sendable {
    enum ParserError: LocalizedError, Equatable {
        case headersTooLarge
        case bodyTooLarge
        case malformedRequest
        case unsupportedHTTPVersion
        case unsupportedTransferEncoding
        case invalidContentLength
        case unexpectedBody
        case pipeliningNotSupported

        var status: Int {
            switch self {
            case .headersTooLarge, .bodyTooLarge: 413
            case .unsupportedHTTPVersion: 505
            case .unsupportedTransferEncoding: 501
            case .malformedRequest, .invalidContentLength, .unexpectedBody,
                 .pipeliningNotSupported: 400
            }
        }

        var code: String {
            switch self {
            case .headersTooLarge: "headers_too_large"
            case .bodyTooLarge: "body_too_large"
            case .malformedRequest: "malformed_request"
            case .unsupportedHTTPVersion: "unsupported_http_version"
            case .unsupportedTransferEncoding: "unsupported_transfer_encoding"
            case .invalidContentLength: "invalid_content_length"
            case .unexpectedBody: "unexpected_body"
            case .pipeliningNotSupported: "pipelining_not_supported"
            }
        }

        var errorDescription: String? {
            switch self {
            case .headersTooLarge: "HTTP headers exceed the allowed size."
            case .bodyTooLarge: "HTTP body exceeds the allowed size."
            case .malformedRequest: "The HTTP request is malformed."
            case .unsupportedHTTPVersion: "Only HTTP/1.1 is supported."
            case .unsupportedTransferEncoding: "Transfer-Encoding is not supported."
            case .invalidContentLength: "Content-Length is invalid."
            case .unexpectedBody: "This method does not accept a request body."
            case .pipeliningNotSupported: "HTTP pipelining is not supported."
            }
        }
    }

    private var buffer = Data()
    private var parsedHead: ParsedHead?
    private var completed = false
    private let maximumHeaderBytes: Int
    private let maximumHeaderCount: Int
    private let maximumBodyBytes: Int

    init(
        maximumHeaderBytes: Int = LocalBridgeContract.maximumHeaderBytes,
        maximumHeaderCount: Int = LocalBridgeContract.maximumHeaderCount,
        maximumBodyBytes: Int = LocalBridgeContract.maximumRequestBodyBytes
    ) {
        self.maximumHeaderBytes = maximumHeaderBytes
        self.maximumHeaderCount = maximumHeaderCount
        self.maximumBodyBytes = maximumBodyBytes
    }

    mutating func append(_ data: Data) throws -> HTTPRequest? {
        guard !completed else { throw ParserError.pipeliningNotSupported }
        buffer.append(data)

        if parsedHead == nil {
            guard let separatorRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                guard buffer.count <= maximumHeaderBytes else {
                    throw ParserError.headersTooLarge
                }
                return nil
            }
            guard separatorRange.upperBound <= maximumHeaderBytes else {
                throw ParserError.headersTooLarge
            }
            let headerData = buffer[..<separatorRange.lowerBound]
            parsedHead = try parseHead(Data(headerData))
            buffer.removeSubrange(..<separatorRange.upperBound)
        }

        guard let parsedHead else { return nil }
        guard parsedHead.contentLength <= maximumBodyBytes else {
            throw ParserError.bodyTooLarge
        }
        guard buffer.count >= parsedHead.contentLength else { return nil }
        guard buffer.count == parsedHead.contentLength else {
            throw ParserError.pipeliningNotSupported
        }
        completed = true
        return HTTPRequest(
            method: parsedHead.method,
            target: parsedHead.target,
            version: parsedHead.version,
            headers: parsedHead.headers,
            body: buffer
        )
    }

    private func parseHead(_ data: Data) throws -> ParsedHead {
        guard data.allSatisfy({ byte in
            byte == 9 || (byte >= 32 && byte <= 126) || byte == 13 || byte == 10
        }) else {
            throw ParserError.malformedRequest
        }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw ParserError.malformedRequest
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !parts[2].isEmpty,
              parts[1].first == "/"
        else {
            throw ParserError.malformedRequest
        }
        let method = String(parts[0])
        guard method.allSatisfy({ $0.isASCII && ($0.isUppercase || $0 == "-") }) else {
            throw ParserError.malformedRequest
        }
        let version = String(parts[2])
        guard version == "HTTP/1.1" else {
            throw ParserError.unsupportedHTTPVersion
        }

        var headers: [String: String] = [:]
        var duplicateSensitiveHeaders = Set<String>()
        let sensitiveHeaders = Set(["host", "content-length", "authorization", "origin"])
        let headerLines = lines.dropFirst()
        guard headerLines.count <= maximumHeaderCount else {
            throw ParserError.headersTooLarge
        }
        for line in headerLines {
            guard !line.isEmpty,
                  line.first != " ",
                  line.first != "\t",
                  let colon = line.firstIndex(of: ":")
            else {
                throw ParserError.malformedRequest
            }
            let rawName = String(line[..<colon])
            guard !rawName.isEmpty, rawName.utf8.allSatisfy(isHeaderNameByte) else {
                throw ParserError.malformedRequest
            }
            let name = rawName.lowercased()
            let valueStart = line.index(after: colon)
            let value = line[valueStart...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.contains("\r"), !value.contains("\n") else {
                throw ParserError.malformedRequest
            }
            if headers[name] != nil {
                if sensitiveHeaders.contains(name) {
                    duplicateSensitiveHeaders.insert(name)
                } else {
                    headers[name] = headers[name, default: ""] + "," + value
                }
            } else {
                headers[name] = value
            }
        }
        guard duplicateSensitiveHeaders.isEmpty, headers["host"] != nil else {
            throw ParserError.malformedRequest
        }
        if headers["transfer-encoding"] != nil {
            throw ParserError.unsupportedTransferEncoding
        }

        let contentLength: Int
        if let rawContentLength = headers["content-length"] {
            guard !rawContentLength.isEmpty,
                  rawContentLength.allSatisfy(\.isNumber),
                  let value = Int(rawContentLength),
                  value >= 0
            else {
                throw ParserError.invalidContentLength
            }
            contentLength = value
        } else {
            contentLength = 0
        }

        if ["POST", "PUT", "PATCH"].contains(method), headers["content-length"] == nil {
            throw ParserError.invalidContentLength
        }
        if ["GET", "HEAD", "DELETE"].contains(method), contentLength != 0 {
            throw ParserError.unexpectedBody
        }

        return ParsedHead(
            method: method,
            target: String(parts[1]),
            version: version,
            headers: headers,
            contentLength: contentLength
        )
    }

    private func isHeaderNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122:
            true
        case 33, 35...39, 42, 43, 45, 46, 94, 95, 96, 124, 126:
            true
        default:
            false
        }
    }

    private struct ParsedHead: Sendable {
        var method: String
        var target: String
        var version: String
        var headers: [String: String]
        var contentLength: Int
    }
}
