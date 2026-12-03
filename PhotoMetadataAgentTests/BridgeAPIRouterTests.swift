import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

@MainActor
final class BridgeAPIRouterTests: XCTestCase {
    private let context = BridgeRequestContext(
        remoteAddress: "192.168.1.10",
        localAddress: "192.168.1.20",
        localPort: 8123
    )

    func testCapabilitiesIsPublicButStillValidatesLocalHost() async throws {
        let backend = RouterBackendFixture()
        let response = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/capabilities"),
            context: context,
            backend: backend
        )
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["Cache-Control"], "no-store")
        XCTAssertEqual(response.headers["X-Content-Type-Options"], "nosniff")
        let value: BridgeCapabilitiesResponse = try decode(response)
        XCTAssertEqual(value.contractVersion, LocalBridgeContract.version)
        XCTAssertTrue(value.icloudDownloadSupported)
        XCTAssertTrue(value.availableScopes.contains(.icloud))
        guard case .data(let responseData) = response.body else {
            return XCTFail("Capabilities response must be JSON data")
        }
        let responseObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: responseData) as? [String: Any]
        )
        XCTAssertEqual(responseObject["icloud_download_supported"] as? Bool, true)
        XCTAssertNil(responseObject["i_cloud_download_supported"])
        XCTAssertEqual(responseObject["contract_version"] as? String, PhotoCourierContract.version)
        XCTAssertNil(responseObject["metadata_contract_version"])
        XCTAssertNil(responseObject["image_contract_version"])

        let hostile = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/capabilities", host: "example.com:8123"),
            context: context,
            backend: backend
        )
        XCTAssertEqual(hostile.status, 403)
        XCTAssertEqual(try errorCode(hostile), "host_not_allowed")
    }

    func testRootIsNonExecutableAndPointsAgentsToOpenAPI() async throws {
        let response = await BridgeAPIRouter().route(
            request(method: "GET", target: "/", headers: ["accept-language": "en"]),
            context: context,
            backend: RouterBackendFixture()
        )

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["Content-Type"], "text/plain; charset=utf-8")
        XCTAssertEqual(response.headers["Content-Security-Policy"], "default-src 'none'; frame-ancestors 'none'")
        guard case .data(let data) = response.body else {
            return XCTFail("Root response must be static text")
        }
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("/openapi.json"))
        XCTAssertTrue(text.contains("/v1/jobs/<job_identifier>"))
        XCTAssertTrue(text.contains("/v1/image-exports"))
        XCTAssertTrue(text.contains("OPEN the saved"))
        XCTAssertTrue(text.contains("--pinnedpubkey"))
        XCTAssertTrue(text.contains("max \(LocalBridgeContract.maximumDateRangeDays) days"))
        XCTAssertFalse(text.contains("\\#("))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("<script"))
    }

    func testGuideUsesTheAppLanguageOrTheRequestedTranslation() async throws {
        let app = BridgeWebPage.GuideLanguage.appLanguage
        let cases: [(String?, BridgeWebPage.GuideLanguage)] = [
            (nil, app), ("ja", app), ("en-US", .english), ("zh-CN", .simplifiedChinese),
            ("en;q=0.3, zh-Hans;q=0.9", .simplifiedChinese), ("en;q=0, *;q=0.8", .simplifiedChinese),
            ("zh;q=0, en;q=0.8", .english), ("zh-Hant, en;q=0.8", .english),
            ("zh-TW, en;q=0.7", .english), ("zh-Hans-TW, en;q=0.5", .simplifiedChinese)
        ]
        for (header, expected) in cases {
            let response = await BridgeAPIRouter().route(
                request(method: "GET", target: "/", headers: header.map { ["accept-language": $0] } ?? [:]),
                context: context, backend: RouterBackendFixture()
            )
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["Content-Language"], expected.rawValue)
            XCTAssertEqual(response.headers["Vary"], "Accept-Language")
            guard case .data(let data) = response.body else { return XCTFail("Expected a text guide") }
            let guide = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(guide, BridgeWebPage.agentGuide(in: expected))
            XCTAssertEqual(guide.hasPrefix("Photo Courier:"), expected == .english)
            for marker in ["--pinnedpubkey", "/openapi.json", "allow_icloud_download", "token_address_mismatch",
                           "X-Pairing-Secret", "files[].download_url", "DELETE /v1/jobs/<job_identifier>"] {
                XCTAssertTrue(guide.contains(marker), marker)
            }
            XCTAssertFalse(guide.contains("{max"))
            XCTAssertFalse(guide.contains("{previewEdge}"))
            XCTAssertFalse(guide.contains("{tokenSeconds}"))
        }
    }

    func testGuideHonorsExplicitExclusionOfBothLanguages() async throws {
        for header in ["*;q=0", "zh;q=0, en;q=0", "fr, en;q=0, zh-Hans;q=0"] {
            let response = await BridgeAPIRouter().route(
                request(method: "GET", target: "/", headers: ["accept-language": header]),
                context: context, backend: RouterBackendFixture()
            )
            XCTAssertEqual(response.status, 406)
            XCTAssertEqual(response.headers["Vary"], "Accept-Language")
            XCTAssertEqual(try errorCode(response), "guide_language_not_acceptable")
        }
    }

    func testPairingRequiresJSONAndReturnsPollingContract() async throws {
        let backend = RouterBackendFixture()
        let missingContentType = await BridgeAPIRouter().route(
            request(method: "POST", target: "/v1/pairings", body: Data("{}".utf8)),
            context: context,
            backend: backend
        )
        XCTAssertEqual(missingContentType.status, 415)

        let missingScopes = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/pairings",
                headers: ["content-type": "application/json"],
                body: Data(#"{"client_name":"Codex"}"#.utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(missingScopes.status, 400)
        XCTAssertEqual(try errorCode(missingScopes), "invalid_json")

        let body = try JSONEncoder.snakeCase.encode(
            BridgePairingCreateRequest(clientName: "Codex", requestedScopes: [.metadata])
        )
        let accepted = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/pairings",
                headers: ["content-type": "application/json"],
                body: body
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(accepted.status, 202)
        XCTAssertEqual(backend.createdPairingName, "Codex")

        let unknownField = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/pairings",
                headers: ["content-type": "application/json"],
                body: Data(#"{"client_name":"Codex","requested_scopes":["metadata"],"unexpected":true}"#.utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(unknownField.status, 400)
        XCTAssertEqual(try errorCode(unknownField), "unknown_field")
    }

    func testProtectedRoutesRequireBearerToken() async throws {
        let backend = RouterBackendFixture()
        let body = try JSONEncoder.snakeCase.encode(BridgeMetadataExportAPIRequest(
            start: "2026-07-01",
            endExclusive: "2026-07-02"
        ))
        let unauthorized = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/metadata-exports",
                headers: ["content-type": "application/json"],
                body: body
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(unauthorized.status, 401)
        XCTAssertEqual(try errorCode(unauthorized), "not_authorized")

        let authorized = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/metadata-exports",
                headers: [
                    "authorization": "Bearer \(RouterBackendFixture.validToken)",
                    "content-type": "application/json",
                ],
                body: body
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(authorized.status, 202)
        XCTAssertEqual(backend.metadataRequest?.start, "2026-07-01")
    }

    func testInvalidJSONAndUnknownRoutesReturnStableErrors() async throws {
        let backend = RouterBackendFixture()
        let invalid = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/pairings",
                headers: ["content-type": "application/json"],
                body: Data("not-json".utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(invalid.status, 400)
        XCTAssertEqual(try errorCode(invalid), "invalid_json")

        let unknown = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/does-not-exist"),
            context: context,
            backend: backend
        )
        XCTAssertEqual(unknown.status, 401, "Protected namespace must not reveal routes before authorization")
    }

    func testOpenAPIDocumentIsValidJSON() throws {
        let data = Data(BridgeWebPage.openAPI.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["openapi"] as? String, "3.1.0")
        XCTAssertEqual(
            ((object["info"] as? [String: Any])?["version"] as? String),
            PhotoCourierContract.openAPIVersion
        )
        XCTAssertNotNil(object["paths"] as? [String: Any])

        let components = try XCTUnwrap(object["components"] as? [String: Any])
        let schemas = try XCTUnwrap(components["schemas"] as? [String: Any])
        let pairing = try XCTUnwrap(schemas["PairingRequest"] as? [String: Any])
        XCTAssertTrue((pairing["required"] as? [String])?.contains("requested_scopes") == true)
        let capabilities = try XCTUnwrap(schemas["Capabilities"] as? [String: Any])
        let capabilityProperties = try XCTUnwrap(capabilities["properties"] as? [String: Any])
        let icloud = try XCTUnwrap(capabilityProperties["icloud_download_supported"] as? [String: Any])
        XCTAssertEqual(icloud["const"] as? Bool, BridgeCapabilitiesResponse().icloudDownloadSupported)
        let contractVersion = try XCTUnwrap(capabilityProperties["contract_version"] as? [String: Any])
        XCTAssertEqual(contractVersion["const"] as? String, PhotoCourierContract.version)
        XCTAssertNil(capabilityProperties["metadata_contract_version"])
        XCTAssertNil(capabilityProperties["image_contract_version"])

        let imageRequest = try XCTUnwrap(schemas["ImageExportRequest"] as? [String: Any])
        let imageProperties = try XCTUnwrap(imageRequest["properties"] as? [String: Any])
        let identifiers = try XCTUnwrap(imageProperties["asset_identifiers"] as? [String: Any])
        XCTAssertNil(identifiers["maxItems"])
        XCTAssertNotNil(imageProperties["allow_icloud_download"])

        let metadataRequest = try XCTUnwrap(schemas["MetadataExportRequest"] as? [String: Any])
        let metadataProperties = try XCTUnwrap(metadataRequest["properties"] as? [String: Any])
        XCTAssertNotNil(metadataProperties["allow_icloud_download"])
    }

    /// The only required-reason API is UserDefaults for the appearance setting, read by this app alone.
    func testPrivacyManifestDeclaresNoTrackingCollectionAndOnlyAppOwnUserDefaults() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestURL = projectRoot.appendingPathComponent("PhotoMetadataAgent/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((manifest["NSPrivacyTrackingDomains"] as? [Any])?.count, 0)
        XCTAssertEqual((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
        let accessedAPIs = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        XCTAssertEqual(accessedAPIs.count, 1)
        XCTAssertEqual(accessedAPIs.first?["NSPrivacyAccessedAPIType"] as? String, "NSPrivacyAccessedAPICategoryUserDefaults")
        XCTAssertEqual(accessedAPIs.first?["NSPrivacyAccessedAPITypeReasons"] as? [String], ["CA92.1"])
    }

    func testAllPublicArtifactsUseOneContractVersion() {
        XCTAssertEqual(PhotoCourierContract.version, "photo-courier/1.0")
        XCTAssertEqual(AgentContract.version, PhotoCourierContract.version)
        XCTAssertEqual(ImageExportContract.version, PhotoCourierContract.version)
        XCTAssertEqual(LocalBridgeContract.version, PhotoCourierContract.version)
    }

    func testEnglishAndSimplifiedChineseResourcesHaveMatchingKeys() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resourceRoot = projectRoot.appendingPathComponent("PhotoMetadataAgent", isDirectory: true)

        let english = try stringsDictionary(at: resourceRoot.appendingPathComponent("en.lproj/Localizable.strings"))
        let chinese = try stringsDictionary(at: resourceRoot.appendingPathComponent("zh-Hans.lproj/Localizable.strings"))
        XCTAssertEqual(Set(english.keys), Set(chinese.keys))
        XCTAssertEqual(english["Photo Courier"], "Photo Courier")
        XCTAssertEqual(chinese["Photo Courier"], "照片信使")
        XCTAssertEqual(chinese["Agent Read History"], "Agent 对照片的读取记录")
        XCTAssertEqual(chinese["Privacy & Security"], "隐私与安全")
        XCTAssertEqual(chinese["Copy Connection Details"], "复制连接信息")
        XCTAssertEqual(chinese["Copied. Paste into Your Agent"], "已复制，请粘贴给 Agent")

        for instructions in [english["Agent connection instructions"], chinese["Agent connection instructions"]] {
            let value = try XCTUnwrap(instructions)
            XCTAssertTrue(value.contains("GET /"))
            XCTAssertTrue(value.contains("--insecure"))
            XCTAssertTrue(value.contains("--pinnedpubkey"))
        }

        let englishInfo = try stringsDictionary(at: resourceRoot.appendingPathComponent("en.lproj/InfoPlist.strings"))
        let chineseInfo = try stringsDictionary(at: resourceRoot.appendingPathComponent("zh-Hans.lproj/InfoPlist.strings"))
        XCTAssertEqual(Set(englishInfo.keys), Set(chineseInfo.keys))
        XCTAssertEqual(chineseInfo["CFBundleDisplayName"], "照片信使")
        XCTAssertNotNil(chineseInfo["NSPhotoLibraryUsageDescription"])
        XCTAssertNotNil(chineseInfo["NSLocalNetworkUsageDescription"])
        XCTAssertFalse(chineseInfo["NSLocalNetworkUsageDescription"]?.contains("USB") == true)
    }

    func testEnglishPluralRulesCoverCountedStrings() throws {
        let resourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PhotoMetadataAgent", isDirectory: true)
        let english = try stringsDictionary(at: resourceRoot.appendingPathComponent("en.lproj/Localizable.strings"))
        let data = try Data(contentsOf: resourceRoot.appendingPathComponent("en.lproj/Localizable.stringsdict"))
        let plurals = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]])

        let counted = Set(english.keys.filter { $0.contains("%lld") && $0 != "%lld" })
        XCTAssertEqual(Set(plurals.keys), counted)
        for (key, entry) in plurals {
            let rule = try XCTUnwrap(entry["n"] as? [String: String], key)
            XCTAssertEqual(rule["NSStringFormatSpecTypeKey"], "NSStringPluralRuleType", key)
            XCTAssertNotNil(rule["one"], key)
            XCTAssertNotNil(rule["other"], key)
        }
    }

    /// Chinese lives only in zh-Hans resources; API messages for agents stay English like `GET /` and OpenAPI.
    func testSwiftSourcesContainNoHardCodedChinese() throws {
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PhotoMetadataAgent", isDirectory: true)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let han = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            XCTAssertFalse(han, url.lastPathComponent)
        }
    }

    private func stringsDictionary(at url: URL) throws -> [String: String] {
        let data = try Data(contentsOf: url)
        let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(value as? [String: String])
    }

    func testTokenFromAnotherAddressGetsItsOwnCodeAndDeleteCancelsJob() async throws {
        let backend = RouterBackendFixture()
        let mismatch = await BridgeAPIRouter().route(
            request(
                method: "GET",
                target: "/v1/jobs/00000000-0000-0000-0000-000000000002",
                headers: ["authorization": "Bearer \(RouterBackendFixture.otherAddressToken)"]
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(mismatch.status, 401)
        XCTAssertEqual(try errorCode(mismatch), "token_address_mismatch")

        let unknown = await BridgeAPIRouter().route(
            request(
                method: "GET",
                target: "/v1/jobs/00000000-0000-0000-0000-000000000002",
                headers: ["authorization": "Bearer unknown-token"]
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(try errorCode(unknown), "not_authorized")

        let cancelled = await BridgeAPIRouter().route(
            request(
                method: "DELETE",
                target: "/v1/jobs/00000000-0000-0000-0000-000000000002",
                headers: ["authorization": "Bearer \(RouterBackendFixture.validToken)"]
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(cancelled.status, 200)
        let value: BridgeJobStatusResponse = try decode(cancelled)
        XCTAssertEqual(value.state, .cancelled)
    }

    func testSessionAndAlbumsNeedATokenAndFilterFieldsAreAccepted() async throws {
        let backend = RouterBackendFixture()
        let auth = ["authorization": "Bearer \(RouterBackendFixture.validToken)"]
        let session = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/session", headers: auth),
            context: context,
            backend: backend
        )
        XCTAssertEqual(session.status, 200)
        let sessionValue: BridgeSessionResponse = try decode(session)
        XCTAssertEqual(sessionValue.clientName, "Codex")

        let anonymous = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/albums"),
            context: context,
            backend: backend
        )
        XCTAssertEqual(anonymous.status, 401)

        let filtered = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/metadata-exports",
                headers: auth.merging(["content-type": "application/json"]) { $1 },
                body: Data(#"{"album_identifier":"album-1","favorites_only":true,"exclude_screenshots":true}"#.utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(filtered.status, 202)
        XCTAssertEqual(backend.metadataRequest?.albumIdentifier, "album-1")
        XCTAssertEqual(backend.metadataRequest?.favoritesOnly, true)
        XCTAssertNil(backend.metadataRequest?.start)
    }

    private func request(
        method: String,
        target: String,
        host: String = "192.168.1.20:8123",
        headers: [String: String] = [:],
        body: Data = Data()
    ) -> HTTPRequest {
        var values = headers
        values["host"] = host
        return HTTPRequest(method: method, target: target, version: "HTTP/1.1", headers: values, body: body)
    }

    private func decode<T: Decodable>(_ response: HTTPResponse) throws -> T {
        guard case .data(let data) = response.body else {
            throw BridgeAPIProblem(status: 500, code: "not_data", message: "fixture expected data")
        }
        return try JSONDecoder.snakeCase.decode(T.self, from: data)
    }

    private func errorCode(_ response: HTTPResponse) throws -> String {
        let value: BridgeAPIErrorResponse = try decode(response)
        return value.error.code
    }

    func testTextSearchEndpointAndCapabilitiesExpose130Features() async throws {
        let backend = RouterBackendFixture()
        let capsResponse = await BridgeAPIRouter().route(
            request(method: "GET", target: "/v1/capabilities"),
            context: context,
            backend: backend
        )
        XCTAssertEqual(capsResponse.status, 200)
        let caps: BridgeCapabilitiesResponse = try decode(capsResponse)
        XCTAssertTrue(caps.onDeviceTextSearchSupported)
        XCTAssertEqual(caps.previewConfirmationThreshold, 20)
        XCTAssertEqual(caps.maximumTextSearchCandidates, 200)
        XCTAssertTrue(caps.availableScopes.contains(.location))

        let badField = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/text-searches",
                headers: [
                    "authorization": "Bearer \(RouterBackendFixture.validToken)",
                    "content-type": "application/json",
                ],
                body: Data(#"{"query":"invoice","unexpected":true}"#.utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(badField.status, 400)
        XCTAssertEqual(try errorCode(badField), "unknown_field")

        let accepted = await BridgeAPIRouter().route(
            request(
                method: "POST",
                target: "/v1/text-searches",
                headers: [
                    "authorization": "Bearer \(RouterBackendFixture.validToken)",
                    "content-type": "application/json",
                ],
                body: Data(#"{"query":"invoice","screenshots_only":true}"#.utf8)
            ),
            context: context,
            backend: backend
        )
        XCTAssertEqual(accepted.status, 202)
        let job: BridgeJobStatusResponse = try decode(accepted)
        XCTAssertEqual(job.kind, .textSearch)
        XCTAssertEqual(backend.textSearchRequest?.query, "invoice")
        XCTAssertEqual(backend.textSearchRequest?.screenshotsOnly, true)
    }
}

@MainActor
private final class RouterBackendFixture: BridgeAPIBackend {
    static let validToken = String(repeating: "t", count: 43)
    static let otherAddressToken = String(repeating: "o", count: 43)
    var createdPairingName: String?
    var metadataRequest: BridgeMetadataExportAPIRequest?
    var textSearchRequest: BridgeTextSearchAPIRequest?
    private let client = BridgeAuthorizedClient(
        identifier: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        displayName: "Codex",
        remoteAddress: "192.168.1.10",
        scopes: Set(BridgeAccessScope.allCases)
    )
    private let jobIdentifier = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    func createPairing(
        _ request: BridgePairingCreateRequest,
        context: BridgeRequestContext
    ) throws -> BridgePairingCreateResponse {
        createdPairingName = request.clientName
        return BridgePairingCreateResponse(
            pairingIdentifier: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            pollSecret: "fixture-secret",
            statusURL: "/v1/pairings/fixture",
            expiresInSeconds: 120
        )
    }

    func pollPairing(
        identifier: UUID,
        pollSecret: String,
        context: BridgeRequestContext
    ) throws -> BridgePairingPollResponse {
        BridgePairingPollResponse(state: .pending)
    }

    func authorize(token: String, context: BridgeRequestContext) -> BridgeAuthorizedClient? {
        token == Self.validToken ? client : nil
    }

    func enforceRequestRateLimit(client: BridgeAuthorizedClient) throws {}

    func isTokenBoundToAnotherAddress(token: String, context: BridgeRequestContext) -> Bool {
        token == Self.otherAddressToken
    }

    func cancelJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse {
        var value = status(kind: .images)
        value.state = .cancelled
        return value
    }

    func createMetadataJob(
        _ request: BridgeMetadataExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        metadataRequest = request
        return status(kind: .metadata)
    }

    func createTextSearchJob(
        _ request: BridgeTextSearchAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        textSearchRequest = request
        return BridgeJobStatusResponse(
            jobIdentifier: UUID(uuidString: "00000000-0000-0000-0000-000000000009")!,
            kind: .textSearch,
            state: .queued,
            createdAt: Date(),
            completedCount: 0,
            totalCount: 0
        )
    }

    func createImageJob(
        _ request: BridgeImageExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        status(kind: .images)
    }

    func jobStatus(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse {
        status(kind: .metadata)
    }

    func jobResult(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeDownloadResource {
        throw BridgeAPIProblem(status: 404, code: "fixture", message: "not used")
    }

    func jobManifest(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeDownloadResource {
        throw BridgeAPIProblem(status: 404, code: "fixture", message: "not used")
    }

    func jobFile(
        identifier: UUID,
        sequence: Int,
        client: BridgeAuthorizedClient
    ) throws -> BridgeDownloadResource {
        throw BridgeAPIProblem(status: 404, code: "fixture", message: "not used")
    }

    private func status(kind: BridgeJobKind) -> BridgeJobStatusResponse {
        BridgeJobStatusResponse(
            jobIdentifier: jobIdentifier,
            kind: kind,
            state: .queued,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            completedCount: 0,
            totalCount: 0
        )
    }
}

private extension JSONEncoder {
    static var snakeCase: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

private extension JSONDecoder {
    static var snakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
