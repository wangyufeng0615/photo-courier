import CryptoKit
import Foundation
import Security

protocol BridgeRandomGenerating: Sendable {
    func token(byteCount: Int) throws -> String
}

struct SystemBridgeRandomGenerator: BridgeRandomGenerating {
    func token(byteCount: Int) throws -> String {
        precondition(byteCount > 0)
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let count = bytes.count
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw BridgeAPIProblem(
                status: 500,
                code: "secure_random_failed",
                message: "Could not create a secure session."
            )
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum BridgeTokenSecurity {
    static func digest(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    static func matches(_ token: String, digest expected: Data) -> Bool {
        let actual = digest(token)
        guard actual.count == expected.count else { return false }
        return zip(actual, expected).reduce(UInt8(0)) { result, pair in
            result | (pair.0 ^ pair.1)
        } == 0
    }
}

enum BridgeRequestSecurity {
    static func validateAuthority(
        request: HTTPRequest,
        context: BridgeRequestContext
    ) throws {
        guard let hostHeader = request.header("host"),
              let requestAuthority = parseAuthority(hostHeader)
        else {
            throw BridgeAPIProblem(status: 400, code: "invalid_host", message: "Invalid Host header.")
        }

        let requestHost = normalizeHost(requestAuthority.host)
        let localHost = context.localAddress.map(normalizeHost)
        let localHostNames = Set(context.localHostNames.map(normalizeHost))
        let hostAllowed = requestHost == localHost
            || requestHost == "localhost"
            || requestHost == "127.0.0.1"
            || requestHost == "::1"
            || localHostNames.contains(requestHost)
            // Bonjour's advertised target can differ from gethostname() on iOS.
            // Treat the local namespace as routing only; TLS pinning and pairing establish identity.
            || (context.allowsBonjourHostNames && isValidBonjourLocalHostName(requestHost))
        guard hostAllowed else {
            throw BridgeAPIProblem(status: 403, code: "host_not_allowed", message: "The request is not addressed to this Photo Courier.")
        }
        if let port = requestAuthority.port, port != Int(context.localPort) {
            throw BridgeAPIProblem(status: 403, code: "port_not_allowed", message: "The request port does not match Photo Courier.")
        }

        guard let origin = request.header("origin") else { return }
        guard let originURL = URLComponents(string: origin),
              ["http", "https"].contains(originURL.scheme?.lowercased() ?? ""),
              let originHostValue = originURL.host
        else {
            throw BridgeAPIProblem(status: 403, code: "origin_not_allowed", message: "Origin is not trusted.")
        }
        let originPort = originURL.port ?? (originURL.scheme?.lowercased() == "https" ? 443 : 80)
        let requestPort = requestAuthority.port ?? Int(context.localPort)
        guard normalizeHost(originHostValue) == requestHost, originPort == requestPort else {
            throw BridgeAPIProblem(status: 403, code: "origin_not_allowed", message: "Origin is not trusted.")
        }
    }

    static func bearerToken(from request: HTTPRequest) -> String? {
        guard let value = request.header("authorization") else { return nil }
        let parts = value.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2,
              String(parts[0]).caseInsensitiveCompare("Bearer") == .orderedSame,
              parts[1].count >= 32,
              parts[1].count <= 256
        else {
            return nil
        }
        return String(parts[1])
    }

    private static func parseAuthority(_ value: String) -> (host: String, port: Int?)? {
        guard !value.contains("/"),
              let components = URLComponents(string: "http://\(value)"),
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }
        return (host, components.port)
    }

    private static func normalizeHost(_ value: String) -> String {
        let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
            .split(separator: "%", maxSplits: 1)
            .first
            .map(String.init) ?? value.lowercased()
        return normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
    }

    static func isValidBonjourLocalHostName(_ hostName: String) -> Bool {
        let normalized = normalizeHost(hostName)
        guard normalized.count <= 253,
              normalized.hasSuffix(".local"),
              normalized != ".local"
        else {
            return false
        }
        let allowedCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return normalized.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard !label.isEmpty,
                  label.count <= 63,
                  label.first != "-",
                  label.last != "-"
            else {
                return false
            }
            return label.unicodeScalars.allSatisfy(allowedCharacters.contains)
        }
    }

}

final class BridgeRateLimiter: @unchecked Sendable {
    private struct Bucket {
        var timestamps: [Date] = []
    }

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]
    private let limit: Int
    private let interval: TimeInterval
    private let now: @Sendable () -> Date

    init(
        limit: Int,
        interval: TimeInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.limit = limit
        self.interval = interval
        self.now = now
    }

    func allow(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let current = now()
        let cutoff = current.addingTimeInterval(-interval)
        var bucket = buckets[key] ?? Bucket()
        bucket.timestamps.removeAll { $0 <= cutoff }
        guard bucket.timestamps.count < limit else {
            buckets[key] = bucket
            return false
        }
        bucket.timestamps.append(current)
        buckets[key] = bucket
        return true
    }

    func reset() {
        lock.lock()
        buckets.removeAll()
        lock.unlock()
    }
}
