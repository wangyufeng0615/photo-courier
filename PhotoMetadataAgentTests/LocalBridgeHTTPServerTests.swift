import Foundation
import Network
import Security
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class LocalBridgeHTTPServerTests: XCTestCase {
    func testCopiedAddressExcludesVPNCellularAndUnscopedIPv6() {
        XCTAssertTrue(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "en0", address: "192.168.31.39"))
        XCTAssertTrue(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "en4", address: "fd00::1"))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "utun6", address: "10.5.105.100"))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "pdp_ip0", address: "10.0.0.1"))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "en0", address: "fe80::1"))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionAddress(interfaceName: "awdl0", address: "fd00::2"))
    }

    func testInboundConnectionsMustArriveOnADirectInterface() {
        let port = NWEndpoint.Port(rawValue: 52846)!
        XCTAssertTrue(LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(.hostPort(host: "127.0.0.1", port: port)))
        XCTAssertTrue(LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(.hostPort(host: "::1", port: port)))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(.hostPort(host: "203.0.113.7", port: port)))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(.hostPort(host: "example.local", port: port)))
        XCTAssertFalse(LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(nil))
    }

    func testCopiedAddressPrefersIPv4() {
        XCTAssertEqual(LocalNetworkAddressResolver.preferredAddress(["fd00::1", "192.168.31.39"]), "192.168.31.39")
        XCTAssertEqual(LocalNetworkAddressResolver.preferredAddress(["fd00::1"]), "fd00::1")
        XCTAssertNil(LocalNetworkAddressResolver.preferredAddress([]))
    }

    func testAgentConnectionDetailsCarryPublicKeyPinAndIPv6Endpoint() throws {
        let identity = try LocalTLSIdentity.make()
        var endpoint = LocalBridgeEndpointInfo(
            port: 8123, browserURL: URL(string: "https://[fd00::1]:8123/"),
            bonjourType: LocalBridgeContract.bonjourType,
            publicKeySHA256: identity.publicKeySHA256
        )
        let details = try XCTUnwrap(endpoint.agentConnectionDetails)
        let pin = try XCTUnwrap(endpoint.publicKeyPin)
        XCTAssertTrue(details.contains("https://[fd00::1]:8123/"))
        XCTAssertTrue(details.contains(String(localized: "Public key pin: \(pin)")))
        XCTAssertFalse(details.localizedCaseInsensitiveContains(identity.publicKeySHA256))
        XCTAssertFalse(details.localizedCaseInsensitiveContains("security code"))
        let pinnedBytes = try XCTUnwrap(Data(base64Encoded: String(pin.dropFirst("sha256//".count))))
        XCTAssertEqual(pinnedBytes.map { String(format: "%02X", $0) }.joined(), identity.publicKeySHA256)
        endpoint.browserURL = URL(string: "http://192.168.1.2:8123/")
        XCTAssertFalse(try XCTUnwrap(endpoint.agentConnectionDetails).contains("192.168.1.2"))
        endpoint.browserURL = nil
        XCTAssertTrue(try XCTUnwrap(endpoint.agentConnectionDetails).contains("_photocourier._tcp.local."))
        for fingerprint in [nil, "", "ABCD-EF12", String(repeating: "G", count: 64), String(repeating: "é", count: 32)] as [String?] {
            endpoint.publicKeySHA256 = fingerprint
            XCTAssertNil(endpoint.agentConnectionDetails)
        }
    }

    func testPublicKeyPinIsStableAcrossCertificatesFromTheSameKey() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let first = try LocalTLSIdentity.make(privateKey: key)
        let second = try LocalTLSIdentity.make(privateKey: key, now: Date().addingTimeInterval(3_600))

        XCTAssertNotEqual(first.certificateDER, second.certificateDER)
        XCTAssertEqual(first.publicKeySHA256, second.publicKeySHA256)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, second.certificateDER as CFData))
        XCTAssertEqual(LocalTLSIdentity.publicKeySHA256(of: certificate), first.publicKeySHA256)
    }

    func testProductionTransportAllowsLocalLinksButProhibitsCellular() {
        XCTAssertTrue(LocalBridgeHTTPServer.Configuration.production.prohibitsCellular)
        XCTAssertTrue(LocalBridgeHTTPServer.Configuration.production.advertisesBonjour)
        XCTAssertTrue(LocalBridgeHTTPServer.Configuration.production.usesTLS)
        XCTAssertTrue(LocalBridgeHTTPServer.Configuration.production.persistsTLSKey)
        XCTAssertEqual(LocalBridgeHTTPServer.Configuration.production.preferredPort, LocalBridgeContract.preferredPort)
        XCTAssertFalse(LocalBridgeHTTPServer.Configuration.loopbackTest.persistsTLSKey)
        XCTAssertNil(LocalBridgeHTTPServer.Configuration.loopbackTest.preferredPort)
        XCTAssertFalse(LocalBridgeHTTPServer.Configuration.loopbackTest.prohibitsCellular)
        XCTAssertFalse(LocalBridgeHTTPServer.Configuration.loopbackTest.usesTLS)
    }

    func testLoopbackServerParsesRequestAndSerializesResponse() async throws {
        let contextBox = ContextBox()
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { request, context in
            contextBox.value = context
            guard request.method == "GET", request.path == "/health" else {
                return .text("missing", contentType: "text/plain", status: 404)
            }
            return .text("ready", contentType: "text/plain; charset=utf-8")
        }
        let port = try await start(server)
        defer { server.stop() }

        let response = try await rawRequest(
            port: port,
            request: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        )
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 5\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nready"))
        XCTAssertEqual(contextBox.value?.localPort, port)
        XCTAssertNotEqual(contextBox.value?.remoteAddress, "unknown")
    }

    func testTLSListenerCompletesPinnedHandshakeAndHTTPResponse() async throws {
        let configuration = LocalBridgeHTTPServer.Configuration(
            prohibitsCellular: false,
            advertisesBonjour: false,
            usesTLS: true
        )
        let server = LocalBridgeHTTPServer(configuration: configuration) { request, _ in
            request.path == "/health"
                ? .text("ready", contentType: "text/plain; charset=utf-8")
                : .text("missing", contentType: "text/plain", status: 404)
        }
        let endpoint = try await startInfo(server)
        defer { server.stop() }
        let fingerprint = try XCTUnwrap(endpoint.publicKeySHA256)

        let response = try await rawTLSRequest(
            port: endpoint.port,
            expectedPublicKeySHA256: fingerprint,
            request: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(endpoint.port)\r\nConnection: close\r\n\r\n"
        )

        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nready"))
    }

    func testPreferredPortIsReusedAndFallsBackWhenTaken() async throws {
        var configuration = LocalBridgeHTTPServer.Configuration.loopbackTest
        configuration.preferredPort = UInt16.random(in: 50_000...59_999)
        let first = LocalBridgeHTTPServer(configuration: configuration) { _, _ in
            .text("first", contentType: "text/plain")
        }
        let firstPort = try await start(first)
        defer { first.stop() }
        XCTAssertEqual(firstPort, configuration.preferredPort)

        let second = LocalBridgeHTTPServer(configuration: configuration) { _, _ in
            .text("second", contentType: "text/plain")
        }
        let secondPort = try await start(second)
        defer { second.stop() }
        XCTAssertNotEqual(secondPort, firstPort)

        let response = try await rawRequest(
            port: firstPort,
            request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(firstPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(String(decoding: response, as: UTF8.self).hasSuffix("first"))
    }

    func testLoopbackServerRejectsOversizedBodyAtTransportBoundary() async throws {
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { _, _ in
            .text("should not run", contentType: "text/plain")
        }
        let port = try await start(server)
        defer { server.stop() }

        let response = try await rawRequest(
            port: port,
            request: "POST / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: \(LocalBridgeContract.maximumRequestBodyBytes + 1)\r\n\r\n"
        )
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 413 Content Too Large\r\n"))
        XCTAssertTrue(text.contains("\"code\":\"body_too_large\""))
    }

    func testLoopbackServerStreamsCompleteFileResponse() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoCourierServerTests-\(UUID().uuidString).bin")
        let fileData = Data((0..<(150 * 1_024)).map { UInt8($0 % 251) })
        try fileData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let cleanupExpectation = expectation(description: "temporary file consumed")
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { _, _ in
            HTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: .file(url: fileURL, byteCount: fileData.count) { outcome in
                    XCTAssertTrue(outcome.isComplete)
                    XCTAssertEqual(outcome.bytesSent, fileData.count)
                    try? FileManager.default.removeItem(at: fileURL)
                    cleanupExpectation.fulfill()
                }
            )
        }
        let port = try await start(server)
        defer { server.stop() }

        let response = try await rawRequest(
            port: port,
            request: "GET /file HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        )
        let separator = try XCTUnwrap(response.range(of: Data("\r\n\r\n".utf8)))
        let body = response[separator.upperBound...]
        XCTAssertEqual(body.count, fileData.count)
        XCTAssertEqual(Data(body), fileData)
        await fulfillment(of: [cleanupExpectation], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testClientDisconnectDuringFileResponseStillConsumesTemporaryFile() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoCourierServerAbortTests-\(UUID().uuidString).bin")
        let fileData = Data(repeating: 0xA5, count: 8 * 1_024 * 1_024)
        try fileData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let cleanupExpectation = expectation(description: "aborted response consumed temporary file")
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { _, _ in
            HTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: .file(url: fileURL, byteCount: fileData.count) { outcome in
                    // A client that hangs up mid-file must not count as a delivery.
                    XCTAssertFalse(outcome.isComplete)
                    XCTAssertLessThan(outcome.bytesSent, fileData.count)
                    try? FileManager.default.removeItem(at: fileURL)
                    cleanupExpectation.fulfill()
                }
            )
        }
        let port = try await start(server)
        defer { server.stop() }

        try await abortRequestAfterFirstResponseBytes(
            port: port,
            request: "GET /file HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        )
        await fulfillment(of: [cleanupExpectation], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testStoppingServerDuringFileResponseStillCompletesCallback() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoCourierServerStopTests-\(UUID().uuidString).bin")
        let fileData = Data(repeating: 0xB4, count: 12 * 1_024 * 1_024)
        try fileData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let startedExpectation = expectation(description: "file response started")
        let cleanupExpectation = expectation(description: "server stop invoked file completion")
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { _, _ in
            startedExpectation.fulfill()
            return HTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: .file(url: fileURL, byteCount: fileData.count) { outcome in
                    XCTAssertFalse(outcome.isComplete)
                    try? FileManager.default.removeItem(at: fileURL)
                    cleanupExpectation.fulfill()
                }
            )
        }
        let port = try await start(server)
        let client = StallingHTTPTestClient(
            port: NWEndpoint.Port(rawValue: port)!,
            request: Data("GET /file HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8)
        )
        client.start()
        defer { client.stop() }

        await fulfillment(of: [startedExpectation], timeout: 2)
        try await Task.sleep(for: .milliseconds(30))
        server.stop()

        await fulfillment(of: [cleanupExpectation], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testDisconnectClientsCancelsActiveTransferWithoutStoppingListener() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoCourierServerDisconnectTests-\(UUID().uuidString).bin")
        let fileData = Data(repeating: 0xC3, count: 12 * 1_024 * 1_024)
        try fileData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let startedExpectation = expectation(description: "file response started")
        let cleanupExpectation = expectation(description: "disconnectClients invoked file completion")
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { request, _ in
            if request.path == "/health" {
                return .text("ready", contentType: "text/plain; charset=utf-8")
            }
            startedExpectation.fulfill()
            return HTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: .file(url: fileURL, byteCount: fileData.count) { outcome in
                    XCTAssertFalse(outcome.isComplete)
                    try? FileManager.default.removeItem(at: fileURL)
                    cleanupExpectation.fulfill()
                }
            )
        }
        let port = try await start(server)
        defer { server.stop() }

        let client = StallingHTTPTestClient(
            port: NWEndpoint.Port(rawValue: port)!,
            request: Data("GET /file HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8)
        )
        client.start()
        defer { client.stop() }

        await fulfillment(of: [startedExpectation], timeout: 2)
        try await Task.sleep(for: .milliseconds(30))
        server.disconnectClients()

        await fulfillment(of: [cleanupExpectation], timeout: 2)

        let health = try await rawRequest(
            port: port,
            request: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(String(decoding: health, as: UTF8.self).hasSuffix("\r\n\r\nready"))
    }

    func testEphemeralTLSIdentityIsParseableAndUniquePerKey() throws {
        let first = try LocalTLSIdentity.make()
        let second = try LocalTLSIdentity.make()

        XCTAssertEqual(first.publicKeySHA256.count, 64)
        XCTAssertNotEqual(first.publicKeySHA256, second.publicKeySHA256)

        let certificate = try XCTUnwrap(
            SecCertificateCreateWithData(nil, first.certificateDER as CFData)
        )
        let policy = SecPolicyCreateSSL(true, "127.0.0.1" as CFString)
        var trust: SecTrust?
        XCTAssertEqual(
            SecTrustCreateWithCertificates(certificate, policy, &trust),
            errSecSuccess
        )
        let resolvedTrust = try XCTUnwrap(trust)
        XCTAssertEqual(
            SecTrustSetAnchorCertificates(resolvedTrust, [certificate] as CFArray),
            errSecSuccess
        )
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(resolvedTrust, true), errSecSuccess)
        var trustError: CFError?
        XCTAssertTrue(
            SecTrustEvaluateWithError(resolvedTrust, &trustError),
            trustError.map { CFErrorCopyDescription($0) as String } ?? "Trust evaluation failed"
        )
    }

    func testLoopbackServerContinuesAfterMoreThanEightSequentialConnections() async throws {
        let server = LocalBridgeHTTPServer(configuration: .loopbackTest) { _, _ in
            .text("ready", contentType: "text/plain; charset=utf-8")
        }
        let port = try await start(server)
        defer { server.stop() }

        for sequence in 1...12 {
            let response = try await rawRequest(
                port: port,
                request: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
            )
            let text = String(decoding: response, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"), "Connection \(sequence) did not receive a response")
            XCTAssertTrue(text.hasSuffix("\r\n\r\nready"), "Connection \(sequence) returned an incomplete body")
        }
    }

    private func start(_ server: LocalBridgeHTTPServer) async throws -> UInt16 {
        try await startInfo(server).port
    }

    private func startInfo(_ server: LocalBridgeHTTPServer) async throws -> LocalBridgeEndpointInfo {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate<LocalBridgeEndpointInfo>(continuation)
            do {
                try server.start { state in
                    switch state {
                    case .ready(let info):
                        gate.resume(returning: info)
                    case .failed(let message):
                        gate.resume(throwing: BridgeAPIProblem(status: 500, code: "server_failed", message: message))
                    case .stopped, .starting, .waiting:
                        break
                    }
                }
            } catch {
                gate.resume(throwing: error)
            }
        }
    }

    private func rawRequest(port: UInt16, request: String) async throws -> Data {
        guard let networkPort = NWEndpoint.Port(rawValue: port) else {
            throw BridgeAPIProblem(status: 500, code: "invalid_test_port", message: "Invalid test port")
        }
        return try await withCheckedThrowingContinuation { continuation in
            RawHTTPTestClient(
                port: networkPort,
                request: Data(request.utf8),
                continuation: continuation
            ).start()
        }
    }

    private func rawTLSRequest(
        port: UInt16,
        expectedPublicKeySHA256: String,
        request: String
    ) async throws -> Data {
        guard let networkPort = NWEndpoint.Port(rawValue: port) else {
            throw BridgeAPIProblem(status: 500, code: "invalid_test_port", message: "Invalid test port")
        }
        let tls = NWProtocolTLS.Options()
        let verificationQueue = DispatchQueue(label: "PhotoMetadataAgentTests.TLSVerification")
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let certificates = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                      let certificate = certificates.first else {
                    complete(false)
                    return
                }
                complete(LocalTLSIdentity.publicKeySHA256(of: certificate) == expectedPublicKeySHA256)
            },
            verificationQueue
        )
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        return try await withCheckedThrowingContinuation { continuation in
            RawHTTPTestClient(
                port: networkPort,
                request: Data(request.utf8),
                parameters: parameters,
                continuation: continuation
            ).start()
        }
    }

    private func abortRequestAfterFirstResponseBytes(port: UInt16, request: String) async throws {
        guard let networkPort = NWEndpoint.Port(rawValue: port) else {
            throw BridgeAPIProblem(status: 500, code: "invalid_test_port", message: "Invalid test port")
        }
        try await withCheckedThrowingContinuation { continuation in
            AbortHTTPTestClient(
                port: networkPort,
                request: Data(request.utf8),
                continuation: continuation
            ).start()
        }
    }
}

private final class StallingHTTPTestClient: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let queue = DispatchQueue(label: "PhotoMetadataAgentTests.StallingHTTPTestClient")

    init(port: NWEndpoint.Port, request: Data) {
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        self.request = request
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            if case .ready = state {
                connection.send(content: request, contentContext: .defaultMessage, isComplete: true, completion: .idempotent)
            }
        }
        connection.start(queue: queue)
    }

    func stop() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

private final class AbortHTTPTestClient: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let queue = DispatchQueue(label: "PhotoMetadataAgentTests.AbortHTTPTestClient")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(
        port: NWEndpoint.Port,
        request: Data,
        continuation: CheckedContinuation<Void, Error>
    ) {
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        self.request = request
        self.continuation = continuation
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                connection.send(
                    content: request,
                    contentContext: .defaultMessage,
                    isComplete: true,
                    completion: .contentProcessed { [self] error in
                        if let error {
                            finish(.failure(error))
                        } else {
                            receiveThenAbort()
                        }
                    }
                )
            case .failed(let error):
                finish(.failure(error))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveThenAbort() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_024) { [self] data, _, _, error in
            if let error {
                finish(.failure(error))
                return
            }
            guard let data, !data.isEmpty else {
                finish(.failure(BridgeAPIProblem(
                    status: 500,
                    code: "empty_test_response",
                    message: "Expected response bytes before aborting"
                )))
                return
            }
            connection.cancel()
            finish(.success(()))
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}

private final class RawHTTPTestClient: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let queue = DispatchQueue(label: "PhotoMetadataAgentTests.RawHTTPTestClient")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var response = Data()

    init(
        port: NWEndpoint.Port,
        request: Data,
        parameters: NWParameters = .tcp,
        continuation: CheckedContinuation<Data, Error>
    ) {
        connection = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        self.request = request
        self.continuation = continuation
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                sendRequest()
            case .failed(let error):
                finish(.failure(error))
            case .cancelled:
                finish(.failure(BridgeAPIProblem(
                    status: 500,
                    code: "test_connection_cancelled",
                    message: "Test connection cancelled before receiving a response"
                )))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendRequest() {
        connection.send(content: request, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [self] error in
            if let error {
                finish(.failure(error))
            } else {
                receiveResponse()
            }
        })
    }

    private func receiveResponse() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [self] data, _, isComplete, error in
            if let data {
                response.append(data)
            }
            if let error {
                finish(.failure(error))
            } else if isComplete {
                finish(.success(response))
            } else {
                receiveResponse()
            }
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}

private final class ContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: BridgeRequestContext?

    var value: BridgeRequestContext? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private final class ContinuationGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Value) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let value = continuation
        continuation = nil
        return value
    }
}
