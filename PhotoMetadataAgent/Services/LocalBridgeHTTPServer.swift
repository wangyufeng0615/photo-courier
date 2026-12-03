import Darwin
import Foundation
import Network
import os

/// Transfer diagnostics only: no photo names, paths, tokens, or peer addresses are logged.
/// Readable on a Mac with Console.app filtered to subsystem com.yufeng.PhotoMetadataAgent.
private let transferLog = Logger(subsystem: "com.yufeng.PhotoMetadataAgent", category: "transfer")

struct LocalBridgeEndpointInfo: Equatable, Sendable {
    var port: UInt16
    var browserURL: URL?
    var bonjourType: String
    var publicKeySHA256: String?

    /// `curl --pinnedpubkey` form of the public-key hash, or nil when it is not a valid SHA-256.
    var publicKeyPin: String? {
        guard let hex = publicKeySHA256.map({ Array($0.utf8) }), hex.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        for offset in stride(from: 0, to: hex.count, by: 2) {
            guard let high = Self.hexValue(hex[offset]), let low = Self.hexValue(hex[offset + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return "sha256//" + bytes.base64EncodedString()
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    /// Identity is handed to the agent through the user's clipboard, never Bonjour.
    /// A missing address can fall back to discovery, but missing identity must fail closed.
    var agentConnectionDetails: String? {
        guard let pin = publicKeyPin else { return nil }
        var lines: [String] = []
        if let browserURL, browserURL.scheme == "https", browserURL.port == Int(port) {
            lines.append(String(localized: "Endpoint: \(browserURL.absoluteString)"))
        }
        lines.append(String(localized: "Public key pin: \(pin)"))
        lines.append(String(localized: "Bonjour: \(bonjourType).local."))
        return lines.joined(separator: "\n")
    }
}

enum LocalBridgeServerState: Equatable, Sendable {
    case stopped
    case starting
    case waiting(message: String)
    case ready(LocalBridgeEndpointInfo)
    case failed(message: String)
}

final class LocalBridgeHTTPServer: @unchecked Sendable {
    private static let maximumConcurrentConnections = 8

    struct Configuration: Sendable {
        var prohibitsCellular: Bool
        var advertisesBonjour: Bool
        var usesTLS: Bool
        var persistsTLSKey = false
        var preferredPort: UInt16?

        static let production = Configuration(
            prohibitsCellular: true,
            advertisesBonjour: true,
            usesTLS: true,
            persistsTLSKey: true,
            preferredPort: LocalBridgeContract.preferredPort
        )
        static let loopbackTest = Configuration(
            prohibitsCellular: false,
            advertisesBonjour: false,
            usesTLS: false
        )
    }

    typealias Handler = @Sendable (HTTPRequest, BridgeRequestContext) async -> HTTPResponse
    typealias StateHandler = @Sendable (LocalBridgeServerState) -> Void

    private let queue = DispatchQueue(label: "com.yufeng.PhotoMetadataAgent.local-http", qos: .userInitiated)
    private let lock = NSLock()
    private let handler: Handler
    private let configuration: Configuration
    private var listener: NWListener?
    private var listenerParameters: NWParameters?
    private var canFallBackToAnyPort = false
    private var tlsIdentity: LocalTLSIdentity?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var sessions: [ObjectIdentifier: ConnectionSession] = [:]
    private var stateHandler: StateHandler?

    init(
        configuration: Configuration = .production,
        handler: @escaping Handler
    ) {
        self.configuration = configuration
        self.handler = handler
    }

    func start(stateHandler: @escaping StateHandler) throws {
        lock.lock()
        defer { lock.unlock() }
        guard listener == nil else { return }
        self.stateHandler = stateHandler

        let identity = configuration.usesTLS
            ? try LocalTLSIdentity.make(
                privateKey: configuration.persistsTLSKey ? LocalTLSKeyStore.loadOrCreate() : nil
            )
            : nil
        let parameters: NWParameters
        if let identity {
            parameters = try identity.makeParameters(prohibitsCellular: configuration.prohibitsCellular)
        } else {
            parameters = .tcp
            parameters.allowLocalEndpointReuse = true
            parameters.includePeerToPeer = false
            if configuration.prohibitsCellular {
                parameters.prohibitedInterfaceTypes = [.cellular]
            }
        }
        let preferredPort = configuration.preferredPort.flatMap(NWEndpoint.Port.init(rawValue:))
        let listener = try makeListener(parameters: parameters, port: preferredPort ?? .any)
        self.listener = listener
        listenerParameters = parameters
        canFallBackToAnyPort = preferredPort != nil
        tlsIdentity = identity
        stateHandler(.starting)
        listener.start(queue: queue)
    }

    private func makeListener(parameters: NWParameters, port: NWEndpoint.Port) throws -> NWListener {
        let listener = try NWListener(using: parameters, on: port)
        if configuration.advertisesBonjour {
            listener.service = NWListener.Service(
                name: "Photo Courier",
                type: LocalBridgeContract.bonjourType,
                txtRecord: NetService.data(fromTXTRecord: [
                    "version": Data(LocalBridgeContract.version.utf8),
                    "api": Data("/openapi.json".utf8),
                    "pairing": Data("required".utf8),
                    "transport": Data("https".utf8),
                ])
            )
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.report(listenerState: state, listener: listener)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        return listener
    }

    /// Replaces a listener whose preferred port is taken with one on any free port.
    private func fallBackToAnyPort(replacing failed: NWListener) -> Bool {
        lock.lock()
        guard listener === failed, canFallBackToAnyPort, let parameters = listenerParameters,
              let replacement = try? makeListener(parameters: parameters, port: .any)
        else {
            lock.unlock()
            return false
        }
        canFallBackToAnyPort = false
        listener = replacement
        lock.unlock()
        failed.cancel()
        replacement.start(queue: queue)
        return true
    }

    /// Cancels every active client connection without stopping the listener, used when
    /// the user explicitly disconnects agents while staying in the app.
    func disconnectClients() {
        lock.lock()
        let currentSessions = Array(sessions.values)
        connections.removeAll()
        sessions.removeAll()
        lock.unlock()

        currentSessions.forEach { $0.cancel() }
    }

    func stop() {
        lock.lock()
        let listener = self.listener
        self.listener = nil
        listenerParameters = nil
        tlsIdentity = nil
        let currentSessions = Array(sessions.values)
        connections.removeAll()
        sessions.removeAll()
        let callback = stateHandler
        stateHandler = nil
        lock.unlock()

        listener?.cancel()
        currentSessions.forEach { $0.cancel() }
        callback?(.stopped)
    }

    private func report(listenerState: NWListener.State, listener: NWListener) {
        lock.lock()
        let isCurrent = self.listener === listener
        let publicKeySHA256 = tlsIdentity?.publicKeySHA256
        lock.unlock()
        // A replaced or stopped listener must not overwrite the current state.
        guard isCurrent else { return }
        if case .failed(.posix(.EADDRINUSE)) = listenerState, fallBackToAnyPort(replacing: listener) {
            return
        }
        let state: LocalBridgeServerState
        switch listenerState {
        case .setup:
            state = .starting
        case .waiting(let error):
            state = .waiting(message: Self.userMessage(for: error))
        case .ready:
            guard let port = listener.port?.rawValue else {
                state = .failed(message: "Photo Courier could not get a local port.")
                break
            }
            state = .ready(LocalBridgeEndpointInfo(
                port: port,
                browserURL: LocalNetworkAddressResolver.browserURL(
                    port: port,
                    usesTLS: configuration.usesTLS
                ),
                bonjourType: LocalBridgeContract.bonjourType,
                publicKeySHA256: publicKeySHA256
            ))
        case .failed(let error):
            state = .failed(message: Self.userMessage(for: error))
        case .cancelled:
            state = .stopped
        @unknown default:
            state = .failed(message: "Photo Courier hit an unknown network state.")
        }
        lock.lock()
        let callback = stateHandler
        lock.unlock()
        callback?(state)
    }

    private func accept(_ connection: NWConnection) {
        let identifier = ObjectIdentifier(connection)
        let session = ConnectionSession(
            connection: connection,
            queue: queue,
            handler: handler,
            allowsBonjourHostNames: configuration.advertisesBonjour,
            onFinish: { [weak self] in
                self?.removeConnection(identifier)
            }
        )
        lock.lock()
        guard listener != nil else {
            lock.unlock()
            connection.cancel()
            return
        }
        guard connections.count < Self.maximumConcurrentConnections else {
            lock.unlock()
            connection.cancel()
            return
        }
        connections[identifier] = connection
        sessions[identifier] = session
        lock.unlock()
        session.start()
    }

    private func removeConnection(_ identifier: ObjectIdentifier) {
        lock.lock()
        connections.removeValue(forKey: identifier)
        sessions.removeValue(forKey: identifier)
        lock.unlock()
    }

    private static func userMessage(for error: NWError) -> String {
        if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
            return "Allow Photo Courier to use the local network in Settings."
        }
        return "The local network service is unavailable (\(error.localizedDescription))."
    }
}

private final class ConnectionSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: LocalBridgeHTTPServer.Handler
    private let allowsBonjourHostNames: Bool
    private let onFinish: @Sendable () -> Void
    private var parser = HTTPRequestParser()
    private var timeoutWorkItem: DispatchWorkItem?
    private var didStartReceiving = false
    private var didFinish = false
    private var responseCompletion: (@Sendable (HTTPFileTransferOutcome) -> Void)?
    private var fileBytesSent = 0
    private var fileBytesExpected = 0

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        handler: @escaping LocalBridgeHTTPServer.Handler,
        allowsBonjourHostNames: Bool,
        onFinish: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
        self.allowsBonjourHostNames = allowsBonjourHostNames
        self.onFinish = onFinish
    }

    func start() {
        armTimeout(after: LocalBridgeContract.requestTimeout)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.didStartReceiving else { return }
                // Production only accepts connections that arrived on Wi-Fi, Ethernet, the
                // personal hotspot bridge, or loopback; VPN and cellular peers are dropped.
                if self.allowsBonjourHostNames,
                   !LocalNetworkAddressResolver.isDirectConnectionLocalEndpoint(self.connection.currentPath?.localEndpoint) {
                    self.finish()
                    return
                }
                self.didStartReceiving = true
                self.receive()
            case .failed, .cancelled:
                self.finish()
            case .setup, .preparing, .waiting:
                break
            @unknown default:
                self.finish()
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        queue.async { [self] in
            finish(.connectionClosed, detail: "server stopped")
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, isComplete, error in
            guard let self, !self.didFinish else { return }
            if error != nil {
                self.finish()
                return
            }
            do {
                if let data, !data.isEmpty, let request = try self.parser.append(data) {
                    self.handle(request)
                    return
                }
                if isComplete {
                    self.send(problem: BridgeAPIProblem(
                        status: 400,
                        code: "incomplete_request",
                        message: "Incomplete HTTP request."
                    ))
                } else {
                    self.receive()
                }
            } catch let parserError as HTTPRequestParser.ParserError {
                self.send(problem: BridgeAPIProblem(
                    status: parserError.status,
                    code: parserError.code,
                    message: parserError.localizedDescription
                ))
            } catch {
                self.send(problem: BridgeAPIProblem(status: 400, code: "malformed_request", message: "Invalid HTTP request."))
            }
        }
    }

    private func handle(_ request: HTTPRequest) {
        armTimeout(after: LocalBridgeContract.requestTimeout)
        let context = requestContext()
        Task { [weak self] in
            guard let self else { return }
            let response = await handler(request, context)
            queue.async { [weak self] in
                guard let self else {
                    response.body.completeIfNeeded()
                    return
                }
                self.send(response)
            }
        }
    }

    private func requestContext() -> BridgeRequestContext {
        let remoteAddress = endpointHost(connection.endpoint) ?? "unknown"
        let localEndpoint = connection.currentPath?.localEndpoint
        let localAddress = localEndpoint.flatMap(endpointHost)
        let localPort = localEndpoint.flatMap(endpointPort) ?? 0
        return BridgeRequestContext(
            remoteAddress: remoteAddress,
            localAddress: localAddress,
            localPort: localPort,
            localHostNames: LocalNetworkAddressResolver.localHostnameAliases(),
            allowsBonjourHostNames: allowsBonjourHostNames
        )
    }

    private func endpointHost(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        return String(describing: host)
    }

    private func endpointPort(_ endpoint: NWEndpoint) -> UInt16? {
        guard case .hostPort(_, let port) = endpoint else { return nil }
        return port.rawValue
    }

    private func send(problem: BridgeAPIProblem) {
        send(.json(BridgeAPIErrorResponse(error: .init(code: problem.code, message: problem.message)), status: problem.status))
    }

    private func send(_ response: HTTPResponse) {
        guard !didFinish else {
            response.body.completeIfNeeded()
            return
        }
        var headers = response.headers
        headers["Content-Length"] = String(response.body.byteCount)
        headers["Connection"] = "close"
        headers["Server"] = "PhotoCourier/1.0"
        let headerData = serializeHeaders(status: response.status, headers: headers)
        armTimeout(after: LocalBridgeContract.responseIdleTimeout)

        switch response.body {
        case .data(let data):
            var payload = headerData
            payload.append(data)
            connection.send(
                content: payload,
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in self?.finish() }
            )
        case .file(let url, let expectedByteCount, let onComplete):
            responseCompletion = onComplete
            fileBytesSent = 0
            fileBytesExpected = expectedByteCount
            connection.send(
                content: headerData,
                contentContext: .defaultMessage,
                isComplete: false,
                completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finish(.sendFailed, detail: String(describing: error))
                    return
                }
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    self.sendFile(handle: handle, remaining: expectedByteCount)
                } catch {
                    self.finish(.readFailed, detail: String(describing: error))
                }
                }
            )
        }
    }

    private func sendFile(handle: FileHandle, remaining: Int) {
        armTimeout(after: LocalBridgeContract.responseIdleTimeout)
        guard remaining > 0 else {
            try? handle.close()
            connection.send(
                content: Data(),
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in self?.finish(.completed) }
            )
            return
        }
        do {
            let data = try handle.read(upToCount: min(64 * 1_024, remaining)) ?? Data()
            guard !data.isEmpty else {
                try? handle.close()
                finish(.shortRead, detail: "file ended \(remaining) bytes early")
                return
            }
            let nextRemaining = remaining - data.count
            connection.send(
                content: data,
                contentContext: .defaultMessage,
                isComplete: nextRemaining == 0,
                completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    try? handle.close()
                    self.finish(.sendFailed, detail: String(describing: error))
                    return
                }
                self.fileBytesSent += data.count
                if nextRemaining == 0 {
                    try? handle.close()
                    self.finish(.completed)
                } else {
                    self.sendFile(handle: handle, remaining: nextRemaining)
                }
                }
            )
        } catch {
            try? handle.close()
            finish(.readFailed, detail: String(describing: error))
        }
    }

    private func serializeHeaders(status: Int, headers: [String: String]) -> Data {
        let reason = Self.reasonPhrase(status)
        var lines = ["HTTP/1.1 \(status) \(reason)"]
        for (name, rawValue) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            let value = rawValue.replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            lines.append("\(name): \(value)")
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    /// `reason` only matters while a file body is in flight; plain responses ignore it.
    private func finish(_ reason: HTTPFileTransferOutcome.Reason = .connectionClosed, detail: String? = nil) {
        guard !didFinish else { return }
        didFinish = true
        let completion = responseCompletion
        responseCompletion = nil
        timeoutWorkItem?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        if let completion {
            let outcome = HTTPFileTransferOutcome(
                bytesSent: fileBytesSent,
                expectedBytes: fileBytesExpected,
                reason: reason
            )
            if !outcome.isComplete {
                transferLog.error("file transfer stopped: \(reason.rawValue, privacy: .public) after \(outcome.bytesSent, privacy: .public)/\(outcome.expectedBytes, privacy: .public) bytes; \(detail ?? "-", privacy: .public)")
            }
            completion(outcome)
        }
        onFinish()
    }

    private func armTimeout(after interval: TimeInterval) {
        timeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.finish(.timedOut) }
        timeoutWorkItem = timeout
        queue.asyncAfter(deadline: .now() + interval, execute: timeout)
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 406: "Not Acceptable"
        case 409: "Conflict"
        case 410: "Gone"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 422: "Unprocessable Content"
        case 429: "Too Many Requests"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        case 505: "HTTP Version Not Supported"
        default: "Response"
        }
    }
}

enum LocalNetworkAddressResolver {
    static func browserURL(port: UInt16, usesTLS: Bool) -> URL? {
        guard let address = preferredAddress(localAddresses(directConnectionOnly: true)) else { return nil }
        let host = address.contains(":") ? "[\(address)]" : address
        let scheme = usesTLS ? "https" : "http"
        return URL(string: "\(scheme)://\(host):\(port)/")
    }

    /// Interface order varies between launches; IPv4 keeps the copied endpoint stable and
    /// works with more agent tools than bracketed IPv6 URLs.
    static func preferredAddress(_ addresses: [String]) -> String? {
        addresses.first { !$0.contains(":") } ?? addresses.first
    }

    static func localHostnameAliases() -> [String] {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard gethostname(&buffer, buffer.count) == 0 else { return [] }
        let hostname = String(cString: buffer).lowercased()
        guard !hostname.isEmpty else { return [] }
        if hostname.hasSuffix(".local") {
            return [hostname, String(hostname.dropLast(".local".count))]
        }
        return [hostname, "\(hostname).local"]
    }

    static func isDirectConnectionAddress(interfaceName: String, address: String) -> Bool {
        // Do not hand a VPN, cellular, peer-to-peer, or unscoped link-local IPv6
        // address to another computer. Bonjour remains the fallback.
        (interfaceName.hasPrefix("en") || interfaceName.hasPrefix("bridge"))
            && !address.lowercased().hasPrefix("fe80:")
    }

    static func isDirectConnectionLocalEndpoint(_ endpoint: NWEndpoint?) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let raw: Data
        switch host {
        case .ipv4(let address):
            raw = address.rawValue
        case .ipv6(let address):
            raw = address.asIPv4?.rawValue ?? address.rawValue
        default:
            return false
        }
        return directInterfaceAddressData().contains(raw)
    }

    /// Raw addresses of Wi-Fi/Ethernet (`en*`), hotspot (`bridge*`), and loopback interfaces,
    /// including link-local ones, because this checks where a connection arrived rather than
    /// what to hand out.
    private static func directInterfaceAddressData() -> Set<Data> {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }

        var values: Set<Data> = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current?.pointee {
            defer { current = item.ifa_next }
            guard let address = item.ifa_addr, Int32(item.ifa_flags) & IFF_UP != 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("lo") else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    var value = $0.pointee.sin_addr
                    values.insert(Data(bytes: &value, count: MemoryLayout<in_addr>.size))
                }
            case AF_INET6:
                address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    var value = $0.pointee.sin6_addr
                    var bytes = Data(bytes: &value, count: MemoryLayout<in6_addr>.size)
                    // Darwin embeds the scope ID in bytes 2–3 of link-local addresses.
                    if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 {
                        bytes[2] = 0
                        bytes[3] = 0
                    }
                    values.insert(bytes)
                }
            default:
                continue
            }
        }
        return values
    }

    static func localAddresses(directConnectionOnly: Bool = false) -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }

        var values: [String] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current?.pointee {
            defer { current = item.ifa_next }
            guard let address = item.ifa_addr else { continue }
            let flags = Int32(item.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(
                address,
                length,
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else { continue }
            let value = String(cString: host).split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            if directConnectionOnly && !isDirectConnectionAddress(
                interfaceName: String(cString: item.ifa_name), address: value
            ) { continue }
            guard !value.isEmpty, !values.contains(value) else { continue }
            values.append(value)
        }
        return values.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ value: String) -> Int {
        if value.hasPrefix("10.") || value.hasPrefix("192.168.") { return 0 }
        if value.hasPrefix("172."),
           let second = Int(value.split(separator: ".").dropFirst().first ?? ""),
           16...31 ~= second { return 0 }
        if value.contains(":") && !value.hasPrefix("fe80:") { return 1 }
        if value.hasPrefix("169.254.") || value.hasPrefix("fe80:") { return 2 }
        return 3
    }
}
