import Foundation

@MainActor
final class BridgeSessionManager {
    private enum PairingDecision {
        case pending
        case approved(
            token: String,
            deliveryExpiresAt: Date,
            grantedScopes: Set<BridgeAccessScope>,
            dateWindow: BridgeDateWindow,
            earliestAllowedDate: Date?
        )
        case denied
    }

    private struct Pairing {
        var id: UUID
        var clientName: String
        var clientVersion: String?
        var remoteAddress: String
        var requestedAt: Date
        var expiresAt: Date
        var pollSecretDigest: Data
        var requestedScopes: Set<BridgeAccessScope>
        var decision: PairingDecision

        var publicValue: BridgePendingPairing {
            BridgePendingPairing(
                id: id,
                clientName: clientName,
                clientVersion: clientVersion,
                remoteAddress: remoteAddress,
                requestedAt: requestedAt,
                expiresAt: expiresAt,
                requestedScopes: requestedScopes
            )
        }
    }

    private struct AuthorizedSession {
        var client: BridgeAuthorizedClient
    }

    private var pairings: [UUID: Pairing] = [:]
    private var authorizedSessions: [Data: AuthorizedSession] = [:]
    private let random: any BridgeRandomGenerating
    private let now: @Sendable () -> Date
    private let pairingRateLimiter: BridgeRateLimiter
    private let pairingPollRateLimiter: BridgeRateLimiter

    init(
        random: any BridgeRandomGenerating = SystemBridgeRandomGenerator(),
        now: @escaping @Sendable () -> Date = { Date() },
        pairingRateLimiter: BridgeRateLimiter? = nil,
        pairingPollRateLimiter: BridgeRateLimiter? = nil
    ) {
        self.random = random
        self.now = now
        self.pairingRateLimiter = pairingRateLimiter
            ?? BridgeRateLimiter(limit: 5, interval: 60, now: now)
        self.pairingPollRateLimiter = pairingPollRateLimiter
            ?? BridgeRateLimiter(limit: 1, interval: 1, now: now)
    }

    var pendingPairings: [BridgePendingPairing] {
        removeExpiredPairings()
        return pairings.values
            .filter {
                if case .pending = $0.decision { return true }
                return false
            }
            .map(\.publicValue)
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    var authorizedClientCount: Int {
        authorizedSessions.count
    }

    var authorizedClientNames: [String] {
        Set(authorizedSessions.values.map(\.client.displayName)).sorted()
    }

    func createPairing(
        _ request: BridgePairingCreateRequest,
        context: BridgeRequestContext
    ) throws -> BridgePairingCreateResponse {
        removeExpiredPairings()
        guard pairingRateLimiter.allow(key: context.remoteAddress) else {
            throw BridgeAPIProblem(
                status: 429,
                code: "pairing_rate_limited",
                message: "Too many pairing requests. Try again later."
            )
        }
        guard context.remoteAddress != "unknown" else {
            throw BridgeAPIProblem(status: 400, code: "unknown_client", message: "Could not identify the connecting device.")
        }
        // A newer valid request from the same address replaces its own waiting one, so one host
        // cannot hold every slot; denied requests stay only to report `denied` and take no slot.
        func isReplaceable(_ pairing: Pairing) -> Bool {
            guard case .pending = pairing.decision else { return false }
            return pairing.remoteAddress == context.remoteAddress
        }
        let occupiedSlots = pairings.values.filter {
            if case .denied = $0.decision { return false }
            return !isReplaceable($0)
        }.count
        guard occupiedSlots < LocalBridgeContract.maximumPendingPairings else {
            throw BridgeAPIProblem(
                status: 429,
                code: "too_many_pairings",
                message: "Too many requests are waiting for approval. Ask the user to handle them on the device first."
            )
        }

        let clientName = try sanitize(
            request.clientName,
            maximumLength: LocalBridgeContract.maximumClientNameLength,
            field: "client_name"
        )
        let clientVersion: String?
        if let value = request.clientVersion {
            clientVersion = try sanitize(
                value,
                maximumLength: LocalBridgeContract.maximumClientVersionLength,
                field: "client_version"
            )
        } else {
            clientVersion = nil
        }

        let createdAt = now()
        let scopes = request.requestedScopes
        // Location and iCloud only widen reading, so they cannot be requested on their own.
        guard !scopes.subtracting([.icloud, .location]).isEmpty else {
            throw BridgeAPIProblem(status: 422, code: "invalid_scopes", message: "Request at least one of metadata, preview, or original.")
        }
        let identifier = UUID()
        let pollSecret = try random.token(byteCount: 24)
        pairings = pairings.filter { !isReplaceable($0.value) }
        pairings[identifier] = Pairing(
            id: identifier,
            clientName: clientName,
            clientVersion: clientVersion,
            remoteAddress: context.remoteAddress,
            requestedAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(LocalBridgeContract.pairingLifetime),
            pollSecretDigest: BridgeTokenSecurity.digest(pollSecret),
            requestedScopes: scopes,
            decision: .pending
        )
        return BridgePairingCreateResponse(
            pairingIdentifier: identifier,
            pollSecret: pollSecret,
            statusURL: "/v1/pairings/\(identifier.uuidString.lowercased())",
            expiresInSeconds: Int(LocalBridgeContract.pairingLifetime)
        )
    }

    func approvePairing(
        identifier: UUID,
        grantedScopes: Set<BridgeAccessScope>? = nil,
        dateWindow: BridgeDateWindow = .allAllowed,
        earliestAllowedDate: Date? = nil
    ) throws {
        removeExpiredPairings()
        guard var pairing = pairings[identifier] else {
            throw BridgeAPIProblem(status: 410, code: "pairing_expired", message: "This pairing request has expired.")
        }
        guard case .pending = pairing.decision else {
            throw BridgeAPIProblem(status: 409, code: "pairing_already_decided", message: "This pairing request has already been decided.")
        }
        var effectiveScopes = grantedScopes ?? pairing.requestedScopes
        // Users may downgrade any requested scope, or opt into location when metadata is granted,
        // but never grant an unrequested elevated capability like original or icloud.
        let allowedGrantables = pairing.requestedScopes.union(
            pairing.requestedScopes.contains(.metadata) ? [.location] : []
        )
        effectiveScopes = effectiveScopes.intersection(allowedGrantables)
        if !effectiveScopes.contains(.metadata) {
            effectiveScopes.remove(.location)
        }
        guard !effectiveScopes.subtracting([.icloud, .location]).isEmpty else {
            throw BridgeAPIProblem(status: 422, code: "invalid_scopes", message: "Grant at least one of metadata, preview, or original.")
        }
        let resolvedEarliest = earliestAllowedDate ?? dateWindow.earliestDate(relativeTo: now())
        let token = try random.token(byteCount: 32)
        pairing.decision = .approved(
            token: token,
            deliveryExpiresAt: now().addingTimeInterval(LocalBridgeContract.approvedPairingDeliveryLifetime),
            grantedScopes: effectiveScopes,
            dateWindow: dateWindow,
            earliestAllowedDate: resolvedEarliest
        )
        pairings[identifier] = pairing
    }

    func denyPairing(identifier: UUID) throws {
        removeExpiredPairings()
        guard var pairing = pairings[identifier] else {
            throw BridgeAPIProblem(status: 410, code: "pairing_expired", message: "This pairing request has expired.")
        }
        guard case .pending = pairing.decision else {
            throw BridgeAPIProblem(status: 409, code: "pairing_already_decided", message: "This pairing request has already been decided.")
        }
        pairing.decision = .denied
        pairings[identifier] = pairing
    }

    func pollPairing(
        identifier: UUID,
        pollSecret: String,
        context: BridgeRequestContext
    ) throws -> BridgePairingPollResponse {
        guard let pairing = pairings[identifier] else {
            throw BridgeAPIProblem(status: 410, code: "pairing_expired", message: "This pairing request does not exist or has expired.")
        }
        guard pairing.remoteAddress == context.remoteAddress,
              BridgeTokenSecurity.matches(pollSecret, digest: pairing.pollSecretDigest)
        else {
            throw BridgeAPIProblem(status: 401, code: "invalid_pairing_secret", message: "Invalid pairing poll secret.")
        }
        guard pairingPollRateLimiter.allow(
            key: "\(identifier.uuidString.lowercased())|\(context.remoteAddress)"
        ) else {
            throw BridgeAPIProblem(
                status: 429,
                code: "pairing_poll_rate_limited",
                message: "Polling too fast. Poll at most once per second."
            )
        }
        let current = now()
        guard current < pairing.expiresAt else {
            pairings.removeValue(forKey: identifier)
            return BridgePairingPollResponse(state: .expired)
        }

        switch pairing.decision {
        case .pending:
            return BridgePairingPollResponse(state: .pending)
        case .denied:
            pairings.removeValue(forKey: identifier)
            return BridgePairingPollResponse(state: .denied)
        case .approved(let token, let deliveryExpiresAt, let grantedScopes, let dateWindow, let earliestAllowedDate):
            guard current < deliveryExpiresAt else {
                pairings.removeValue(forKey: identifier)
                return BridgePairingPollResponse(state: .expired)
            }
            let client = BridgeAuthorizedClient(
                identifier: identifier,
                displayName: pairing.clientName,
                remoteAddress: pairing.remoteAddress,
                scopes: grantedScopes,
                dateWindow: dateWindow,
                earliestAllowedDate: earliestAllowedDate
            )
            authorizedSessions[BridgeTokenSecurity.digest(token)] = AuthorizedSession(client: client)
            pairings.removeValue(forKey: identifier)
            return BridgePairingPollResponse(
                state: .approved,
                accessToken: token,
                expiresWhenAppLeavesForeground: true,
                grantedScopes: BridgeAccessScope.allCases.filter(grantedScopes.contains),
                dateWindow: dateWindow,
                earliestAllowedDate: earliestAllowedDate
            )
        }
    }

    func authorize(token: String, context: BridgeRequestContext) -> BridgeAuthorizedClient? {
        let digest = BridgeTokenSecurity.digest(token)
        guard let session = authorizedSessions[digest],
              session.client.remoteAddress == context.remoteAddress
        else { return nil }
        return session.client
    }

    /// True when the token is valid but was issued to another address, such as the same
    /// computer reaching the app over IPv6 after pairing over IPv4. Tokens stay bound to one
    /// address; this only lets the agent tell that apart from a revoked or unknown token.
    func isTokenBoundToAnotherAddress(token: String, context: BridgeRequestContext) -> Bool {
        guard let session = authorizedSessions[BridgeTokenSecurity.digest(token)] else { return false }
        return session.client.remoteAddress != context.remoteAddress
    }

    func clear() {
        pairings.removeAll(keepingCapacity: false)
        authorizedSessions.removeAll(keepingCapacity: false)
        pairingRateLimiter.reset()
        pairingPollRateLimiter.reset()
    }

    private func removeExpiredPairings() {
        let current = now()
        pairings = pairings.filter { _, pairing in
            guard current < pairing.expiresAt else { return false }
            if case .approved(_, let deliveryExpiresAt, _, _, _) = pairing.decision {
                return current < deliveryExpiresAt
            }
            return true
        }
    }

    private func sanitize(
        _ rawValue: String,
        maximumLength: Int,
        field: String
    ) throws -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.count <= maximumLength,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            throw BridgeAPIProblem(
                status: 422,
                code: "invalid_\(field)",
                message: "\(field) is empty, too long, or contains control characters."
            )
        }
        return value
    }
}
