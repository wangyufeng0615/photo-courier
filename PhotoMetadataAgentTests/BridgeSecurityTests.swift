import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class BridgeSecurityTests: XCTestCase {
    private let context = BridgeRequestContext(
        remoteAddress: "192.168.1.10",
        localAddress: "192.168.1.20",
        localPort: 8123
    )

    func testAllowsExactLocalAuthorityAndMatchingBrowserOrigin() {
        XCTAssertNoThrow(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: [
                "host": "192.168.1.20:8123",
                "origin": "http://192.168.1.20:8123",
            ]),
            context: context
        ))
    }

    func testRejectsHostHeaderAndOriginConfusion() {
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "example.com:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: [
                "host": "192.168.1.20:8123",
                "origin": "http://attacker.example:8123",
            ]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "origin_not_allowed")
        }

        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "attacker.example:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
    }

    func testAllowsOnlyExplicitlyKnownBonjourHostname() {
        var namedContext = context
        namedContext.localHostNames = ["iphone-a.local"]
        XCTAssertNoThrow(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "iPhone-A.local:8123"]),
            context: namedContext
        ))
    }

    func testProductionBonjourModeAllowsValidLocalHostAndMatchingOrigin() {
        var bonjourContext = context
        bonjourContext.allowsBonjourHostNames = true
        XCTAssertNoThrow(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: [
                "host": "iPhoneA.local.:8123",
                "origin": "https://iphonea.local:8123",
            ]),
            context: bonjourContext
        ))
        XCTAssertTrue(BridgeRequestSecurity.isValidBonjourLocalHostName("iphone-a.local"))
        XCTAssertFalse(BridgeRequestSecurity.isValidBonjourLocalHostName("attacker.example"))
        XCTAssertFalse(BridgeRequestSecurity.isValidBonjourLocalHostName("-invalid.local"))
        XCTAssertFalse(BridgeRequestSecurity.isValidBonjourLocalHostName("invalid-.local"))
        XCTAssertFalse(BridgeRequestSecurity.isValidBonjourLocalHostName("invalid..local"))
    }

    func testLoopbackModeDoesNotImplicitlyTrustBonjourHostnames() {
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "iphonea.local:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
    }

    func testBonjourHostStillRequiresCurrentPortAndMatchingOrigin() {
        var bonjourContext = context
        bonjourContext.allowsBonjourHostNames = true
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "iphonea.local:8124"]),
            context: bonjourContext
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "port_not_allowed")
        }
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: [
                "host": "iphonea.local:8123",
                "origin": "https://other.local:8123",
            ]),
            context: bonjourContext
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "origin_not_allowed")
        }
    }

    func testRejectsUnverifiedBonjourHostname() {
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "yufeng-work-m5.local:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "yufeng-work-m5.local.:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "-invalid.local:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
        XCTAssertThrowsError(try BridgeRequestSecurity.validateAuthority(
            request: request(headers: ["host": "attacker.example:8123"]),
            context: context
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "host_not_allowed")
        }
    }

    func testBearerParserIsStrict() {
        let token = String(repeating: "a", count: 43)
        XCTAssertEqual(
            BridgeRequestSecurity.bearerToken(from: request(headers: ["authorization": "Bearer \(token)"])),
            token
        )
        XCTAssertNil(BridgeRequestSecurity.bearerToken(from: request(headers: ["authorization": "Basic \(token)"])))
        XCTAssertNil(BridgeRequestSecurity.bearerToken(from: request(headers: ["authorization": "Bearer short"])))
    }

    func testTokenComparisonDetectsSingleByteDifference() {
        let digest = BridgeTokenSecurity.digest("correct-token")
        XCTAssertTrue(BridgeTokenSecurity.matches("correct-token", digest: digest))
        XCTAssertFalse(BridgeTokenSecurity.matches("correct-tokee", digest: digest))
    }

    func testRateLimiterUsesSlidingWindow() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let limiter = BridgeRateLimiter(limit: 2, interval: 60, now: { clock.value })
        XCTAssertTrue(limiter.allow(key: "client"))
        XCTAssertTrue(limiter.allow(key: "client"))
        XCTAssertFalse(limiter.allow(key: "client"))
        clock.advance(61)
        XCTAssertTrue(limiter.allow(key: "client"))
    }

    private func request(headers: [String: String]) -> HTTPRequest {
        HTTPRequest(method: "GET", target: "/", version: "HTTP/1.1", headers: headers, body: Data())
    }
}

private final class TestClock: @unchecked Sendable {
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
