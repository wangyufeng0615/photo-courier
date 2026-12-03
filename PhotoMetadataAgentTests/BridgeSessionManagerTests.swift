import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

@MainActor
final class BridgeSessionManagerTests: XCTestCase {
    func testApprovedTokenIsDeliveredOnceAndBoundToRemoteAddress() throws {
        let random = PredictableRandomGenerator(tokens: ["poll-secret-value", "access-token-value-that-is-long-enough-123"])
        let manager = BridgeSessionManager(random: random)
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: " Codex ", requestedScopes: [.metadata]),
            context: context
        )
        XCTAssertEqual(manager.pendingPairings.first?.clientName, "Codex")
        XCTAssertEqual(manager.pendingPairings.first?.requestedScopes, [.metadata])

        try manager.approvePairing(identifier: created.pairingIdentifier)
        let approved = try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        )
        XCTAssertEqual(approved.state, .approved)
        XCTAssertEqual(approved.accessToken, "access-token-value-that-is-long-enough-123")
        XCTAssertEqual(
            manager.authorize(token: approved.accessToken!, context: context)?.scopes,
            [.metadata]
        )
        XCTAssertNil(manager.authorize(
            token: approved.accessToken!,
            context: makeContext(remote: "192.168.1.11")
        ))
        // Still refused from the other address, but reported as such rather than as unknown.
        XCTAssertTrue(manager.isTokenBoundToAnotherAddress(
            token: approved.accessToken!,
            context: makeContext(remote: "192.168.1.11")
        ))
        XCTAssertFalse(manager.isTokenBoundToAnotherAddress(token: approved.accessToken!, context: context))
        XCTAssertFalse(manager.isTokenBoundToAnotherAddress(token: "unknown", context: context))
        XCTAssertThrowsError(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "pairing_expired")
        }
    }

    func testICloudScopeCannotBeRequestedAlone() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: ["poll-secret-value", "poll-secret-two"]))
        XCTAssertThrowsError(try manager.createPairing(
            .init(clientName: "Codex", requestedScopes: [.icloud]),
            context: makeContext(remote: "192.168.1.10")
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "invalid_scopes")
        }
        XCTAssertNoThrow(try manager.createPairing(
            .init(clientName: "Codex", requestedScopes: [.preview, .icloud]),
            context: makeContext(remote: "192.168.1.10")
        ))
    }

    func testWrongSecretAndWrongRemoteCannotPoll() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: ["poll-secret-value"]))
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: "Claude Code", requestedScopes: [.metadata]),
            context: context
        )

        for (secret, remote) in [("wrong", "192.168.1.10"), (created.pollSecret, "192.168.1.99")] {
            XCTAssertThrowsError(try manager.pollPairing(
                identifier: created.pairingIdentifier,
                pollSecret: secret,
                context: makeContext(remote: remote)
            )) { error in
                XCTAssertEqual((error as? BridgeAPIProblem)?.code, "invalid_pairing_secret")
            }
        }
    }

    func testDeniedPairingReturnsDeniedThenDisappears() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: ["poll-secret-value"]))
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: "Agent", requestedScopes: [.metadata]),
            context: context
        )
        try manager.denyPairing(identifier: created.pairingIdentifier)

        XCTAssertEqual(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).state, .denied)
        XCTAssertTrue(manager.pendingPairings.isEmpty)
    }

    func testNewPairingFromSameAddressReplacesItsWaitingRequest() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: ["secret-one", "secret-two"]))
        let context = makeContext(remote: "192.168.1.10")
        let first = try manager.createPairing(.init(clientName: "First", requestedScopes: [.metadata]), context: context)
        let second = try manager.createPairing(.init(clientName: "Second", requestedScopes: [.metadata]), context: context)

        XCTAssertEqual(manager.pendingPairings.map(\.clientName), ["Second"])
        XCTAssertThrowsError(try manager.pollPairing(
            identifier: first.pairingIdentifier,
            pollSecret: first.pollSecret,
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "pairing_expired")
        }
        XCTAssertEqual(try manager.pollPairing(
            identifier: second.pairingIdentifier,
            pollSecret: second.pollSecret,
            context: context
        ).state, .pending)
    }

    func testInvalidPairingDoesNotCancelTheWaitingRequestFromTheSameAddress() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: ["secret-one"]))
        let context = makeContext(remote: "192.168.1.10")
        _ = try manager.createPairing(.init(clientName: "Agent", requestedScopes: [.metadata]), context: context)
        XCTAssertThrowsError(try manager.createPairing(.init(clientName: "Agent", requestedScopes: []), context: context))
        XCTAssertEqual(manager.pendingPairings.map(\.clientName), ["Agent"])
    }

    func testDeniedPairingsDoNotOccupyWaitingSlots() throws {
        let count = LocalBridgeContract.maximumPendingPairings
        let manager = BridgeSessionManager(
            random: PredictableRandomGenerator(tokens: (0...count).map { "secret-\($0)" })
        )
        for index in 0..<count {
            let created = try manager.createPairing(
                .init(clientName: "Agent \(index)", requestedScopes: [.metadata]),
                context: makeContext(remote: "192.168.1.\(index + 10)")
            )
            try manager.denyPairing(identifier: created.pairingIdentifier)
        }

        XCTAssertNoThrow(try manager.createPairing(
            .init(clientName: "Real Agent", requestedScopes: [.metadata]),
            context: makeContext(remote: "192.168.1.200")
        ))
        XCTAssertEqual(manager.pendingPairings.map(\.clientName), ["Real Agent"])
    }

    func testPairingAndApprovedDeliveryExpire() throws {
        let clock = SessionTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let manager = BridgeSessionManager(
            random: PredictableRandomGenerator(tokens: [
                "poll-one", "poll-two", "access-two-that-is-long-enough-123456789",
            ]),
            now: { clock.value }
        )
        let context = makeContext(remote: "192.168.1.10")
        let expiredPending = try manager.createPairing(
            .init(clientName: "Agent 1", requestedScopes: [.metadata]),
            context: context
        )
        clock.advance(LocalBridgeContract.pairingLifetime + 1)
        XCTAssertEqual(try manager.pollPairing(
            identifier: expiredPending.pairingIdentifier,
            pollSecret: expiredPending.pollSecret,
            context: context
        ).state, .expired)

        let expiredApproval = try manager.createPairing(
            .init(clientName: "Agent 2", requestedScopes: [.metadata]),
            context: context
        )
        try manager.approvePairing(identifier: expiredApproval.pairingIdentifier)
        clock.advance(LocalBridgeContract.approvedPairingDeliveryLifetime + 1)
        XCTAssertEqual(try manager.pollPairing(
            identifier: expiredApproval.pairingIdentifier,
            pollSecret: expiredApproval.pollSecret,
            context: context
        ).state, .expired)
    }

    func testClearRevokesAuthorizedSessions() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: [
            "poll-secret", "access-token-that-is-long-enough-123456789",
        ]))
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: "Agent", requestedScopes: [.metadata]),
            context: context
        )
        try manager.approvePairing(identifier: created.pairingIdentifier)
        let token = try XCTUnwrap(manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).accessToken)
        XCTAssertNotNil(manager.authorize(token: token, context: context))

        manager.clear()
        XCTAssertNil(manager.authorize(token: token, context: context))
        XCTAssertEqual(manager.authorizedClientCount, 0)
    }

    func testApprovedSessionCarriesOnlyRequestedScopes() throws {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: [
            "poll-secret", "access-token-that-is-long-enough-123456789",
        ]))
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: "Agent", requestedScopes: [.metadata, .preview]),
            context: context
        )
        try manager.approvePairing(identifier: created.pairingIdentifier)
        let token = try XCTUnwrap(manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).accessToken)

        XCTAssertEqual(
            manager.authorize(token: token, context: context)?.scopes,
            [.metadata, .preview]
        )
    }

    func testPairingRejectsAnEmptyScopeSet() {
        let manager = BridgeSessionManager(random: PredictableRandomGenerator(tokens: []))
        XCTAssertThrowsError(try manager.createPairing(
            .init(clientName: "Agent", requestedScopes: []),
            context: makeContext(remote: "192.168.1.10")
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "invalid_scopes")
        }
    }

    func testValidPairingPollIsRateLimitedButInvalidSecretsDoNotConsumeBudget() throws {
        let clock = SessionTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let manager = BridgeSessionManager(
            random: PredictableRandomGenerator(tokens: ["poll-secret-value"]),
            now: { clock.value }
        )
        let context = makeContext(remote: "192.168.1.10")
        let created = try manager.createPairing(
            .init(clientName: "Agent", requestedScopes: [.metadata]),
            context: context
        )

        XCTAssertThrowsError(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: "wrong-secret",
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "invalid_pairing_secret")
        }
        XCTAssertEqual(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).state, .pending)
        XCTAssertThrowsError(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "pairing_poll_rate_limited")
        }

        clock.advance(1)
        XCTAssertEqual(try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).state, .pending)
    }

    private func makeContext(remote: String) -> BridgeRequestContext {
        BridgeRequestContext(remoteAddress: remote, localAddress: "192.168.1.20", localPort: 8123)
    }

    func testApprovePairingSupportsScopeDowngradeAndDateWindow() throws {
        let clock = SessionTestClock(Date(timeIntervalSince1970: 1_784_851_200))
        let manager = BridgeSessionManager(
            random: PredictableRandomGenerator(tokens: [
                "poll-secret-downgrade",
                "access-token-downgrade-12345678901234567890",
            ]),
            now: { clock.value }
        )
        let context = BridgeRequestContext(remoteAddress: "192.168.1.90", localAddress: "192.168.1.20", localPort: 8123)
        let created = try manager.createPairing(
            BridgePairingCreateRequest(
                clientName: "Claude",
                requestedScopes: [.metadata, .location, .preview, .original, .icloud]
            ),
            context: context
        )
        try manager.approvePairing(
            identifier: created.pairingIdentifier,
            grantedScopes: [.metadata, .preview],
            dateWindow: .last30Days
        )
        let polled = try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        )
        XCTAssertEqual(polled.state, .approved)
        XCTAssertEqual(polled.grantedScopes, [.metadata, .preview])
        XCTAssertEqual(polled.dateWindow, .last30Days)
        XCTAssertNotNil(polled.earliestAllowedDate)

        let authorized = try XCTUnwrap(manager.authorize(token: try XCTUnwrap(polled.accessToken), context: context))
        XCTAssertEqual(authorized.scopes, [.metadata, .preview])
        XCTAssertFalse(authorized.scopes.contains(.location))
        XCTAssertFalse(authorized.scopes.contains(.original))
        XCTAssertEqual(authorized.dateWindow, .last30Days)
        XCTAssertNotNil(authorized.earliestAllowedDate)
    }

    func testLocationOnlyPairingRequestIsRejectedAndUserCanOptIntoLocation() throws {
        let clock = SessionTestClock(Date(timeIntervalSince1970: 1_784_851_200))
        let manager = BridgeSessionManager(
            random: PredictableRandomGenerator(tokens: [
                "poll-secret-loc",
                "access-token-loc-1234567890123456789012345",
            ]),
            now: { clock.value }
        )
        let context = BridgeRequestContext(remoteAddress: "192.168.1.91", localAddress: "192.168.1.20", localPort: 8123)
        XCTAssertThrowsError(try manager.createPairing(
            BridgePairingCreateRequest(clientName: "Codex", requestedScopes: [.location]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "invalid_scopes")
        }

        let created = try manager.createPairing(
            BridgePairingCreateRequest(clientName: "Codex", requestedScopes: [.metadata, .preview]),
            context: context
        )
        // User opts into location even though agent only asked for metadata + preview, while unrequested original is ignored.
        try manager.approvePairing(
            identifier: created.pairingIdentifier,
            grantedScopes: [.metadata, .location, .preview, .original],
            dateWindow: .last7Days
        )
        let polled = try manager.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        )
        XCTAssertEqual(polled.grantedScopes, [.metadata, .location, .preview])
        XCTAssertEqual(polled.dateWindow, .last7Days)
    }
}

private final class PredictableRandomGenerator: BridgeRandomGenerating, @unchecked Sendable {
    private var tokens: [String]
    init(tokens: [String]) { self.tokens = tokens }

    func token(byteCount: Int) throws -> String {
        guard !tokens.isEmpty else {
            throw BridgeAPIProblem(status: 500, code: "fixture_exhausted", message: "fixture exhausted")
        }
        return tokens.removeFirst()
    }
}

private final class SessionTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }

    var value: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(_ interval: TimeInterval) {
        lock.lock()
        date.addTimeInterval(interval)
        lock.unlock()
    }
}
