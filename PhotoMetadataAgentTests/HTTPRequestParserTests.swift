import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class HTTPRequestParserTests: XCTestCase {
    func testParsesRequestSplitAcrossNetworkReads() throws {
        var parser = HTTPRequestParser()
        XCTAssertNil(try parser.append(Data("POST /v1/pairings HTTP/1.1\r\nHost: 192.168.1.2:8123\r\nContent-".utf8)))
        XCTAssertNil(try parser.append(Data("Type: application/json\r\nContent-Length: 23\r\n\r\n{\"client_name\":\"Co".utf8)))
        let request = try XCTUnwrap(parser.append(Data("dex\"}".utf8)))

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/pairings")
        XCTAssertEqual(request.header("content-type"), "application/json")
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), "{\"client_name\":\"Codex\"}")
    }

    func testRejectsDuplicateSecurityHeaders() {
        assertParserError("malformed_request", request: "GET / HTTP/1.1\r\nHost: localhost\r\nHost: attacker\r\n\r\n")
        assertParserError("malformed_request", request: "GET / HTTP/1.1\r\nHost: localhost\r\nOrigin: a\r\nOrigin: b\r\n\r\n")
    }

    func testRejectsChunkedBodiesAndMissingContentLength() {
        assertParserError(
            "unsupported_transfer_encoding",
            request: "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
        )
        assertParserError("invalid_content_length", request: "POST / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    }

    func testRejectsBodiesOverLimitBeforeReceivingBody() {
        var parser = HTTPRequestParser(maximumHeaderBytes: 1_024, maximumBodyBytes: 10)
        XCTAssertThrowsError(try parser.append(Data(
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\n".utf8
        ))) { error in
            XCTAssertEqual((error as? HTTPRequestParser.ParserError)?.code, "body_too_large")
        }
    }

    func testRejectsPipelinedRequests() {
        assertParserError(
            "pipelining_not_supported",
            request: "GET / HTTP/1.1\r\nHost: localhost\r\n\r\nGET /next HTTP/1.1\r\nHost: localhost\r\n\r\n"
        )
    }

    func testRejectsExcessiveHeaderCountWithinByteLimit() {
        let headers = (0..<101).map { "X-\($0): a" }.joined(separator: "\r\n")
        assertParserError(
            "headers_too_large",
            request: "GET / HTTP/1.1\r\nHost: localhost\r\n\(headers)\r\n\r\n"
        )
    }

    private func assertParserError(
        _ code: String,
        request: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var parser = HTTPRequestParser()
        XCTAssertThrowsError(try parser.append(Data(request.utf8)), file: file, line: line) { error in
            XCTAssertEqual((error as? HTTPRequestParser.ParserError)?.code, code, file: file, line: line)
        }
    }
}
