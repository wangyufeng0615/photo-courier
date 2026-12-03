import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class LocalBridgeValidationTests: XCTestCase {
    func testMetadataRequestUsesSafePrivacyDefaultsAndCanonicalDates() throws {
        let request = try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(
                start: "2026-07-01",
                endExclusive: "2026-07-04",
                timeZoneIdentifier: "Asia/Kuching"
            ),
            generatedRequestIdentifier: "generated-1"
        )

        XCTAssertEqual(request.requestIdentifier, "generated-1")
        XCTAssertEqual(request.timeZoneIdentifier, "Asia/Kuching")
        XCTAssertEqual(request.format, .jsonl)
        XCTAssertFalse(request.includeExtendedMetadata)
    }

    func testDatesAreRequiredUnlessAnAlbumOrTheUsersPickBoundsTheRequest() throws {
        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(favoritesOnly: true),
            generatedRequestIdentifier: "request-1"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "missing_date_range")
        }
        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(start: "2026-07-01"),
            generatedRequestIdentifier: "request-1"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "invalid_date")
        }

        let album = try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(albumIdentifier: "album-1", excludeScreenshots: true),
            generatedRequestIdentifier: "request-1"
        )
        XCTAssertNil(album.startDate)
        XCTAssertEqual(album.albumIdentifier, "album-1")
        XCTAssertTrue(album.excludeScreenshots)
        XCTAssertNil(album.restrictedToIdentifiers)

        let picked = try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(),
            generatedRequestIdentifier: "request-1",
            restrictedToIdentifiers: ["a", "b"]
        )
        XCTAssertEqual(picked.restrictedToIdentifiers, ["a", "b"])

        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(albumIdentifier: ""),
            generatedRequestIdentifier: "request-1"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "invalid_album_identifier")
        }
    }

    func testMetadataRequestRejectsNonexistentAndNoncanonicalDates() {
        for value in ["2026-02-30", "2026-7-01", "01-07-2026"] {
            XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
                from: BridgeMetadataExportAPIRequest(start: value, endExclusive: "2026-08-01"),
                generatedRequestIdentifier: "request-1"
            )) { error in
                XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "invalid_date")
            }
        }
    }

    func testMetadataRequestRejectsInvertedAndOversizedRanges() {
        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(start: "2026-08-03", endExclusive: "2026-08-03"),
            generatedRequestIdentifier: "request-1"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "invalid_date_range")
        }

        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(start: "2025-01-01", endExclusive: "2026-02-01"),
            generatedRequestIdentifier: "request-1"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "date_range_too_large")
        }
    }

    func testImageRequestDefaultsPreviewSizeAndRequiresOriginalOptIn() throws {
        let preview = try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(
                assetIdentifiers: ["asset-1/L0/001"],
                representation: .preview
            ),
            generatedRequestIdentifier: "preview-1",
            originalExportAllowed: false
        )
        XCTAssertEqual(preview.maximumEdgePixels, ImageExportContract.defaultMaximumEdgePixels)

        XCTAssertThrowsError(try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(
                assetIdentifiers: ["asset-1/L0/001"],
                representation: .original
            ),
            generatedRequestIdentifier: "original-1",
            originalExportAllowed: false
        )) { error in
            XCTAssertEqual((error as? PhotoImageExportError)?.code, "scope_not_granted")
        }
    }

    func testImageRequestAllowsLargeBatchesWithoutAFixedPhotoCountLimit() throws {
        let identifiers = (1...1_000).map { "asset-\($0)/L0/001" }

        let preview = try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(
                assetIdentifiers: identifiers,
                representation: .preview
            ),
            generatedRequestIdentifier: "large-preview",
            originalExportAllowed: false
        )
        XCTAssertEqual(preview.assetIdentifiers, identifiers)

        let original = try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(
                assetIdentifiers: identifiers,
                representation: .original
            ),
            generatedRequestIdentifier: "large-original",
            originalExportAllowed: true
        )
        XCTAssertEqual(original.assetIdentifiers, identifiers)
    }

    func testICloudDownloadNeedsTheApprovedICloudScope() throws {
        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(
                start: "2026-07-01",
                endExclusive: "2026-07-02",
                allowIcloudDownload: true
            ),
            generatedRequestIdentifier: "metadata-icloud"
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "scope_not_granted")
        }
        XCTAssertThrowsError(try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(
                assetIdentifiers: ["asset-1/L0/001"],
                representation: .preview,
                allowIcloudDownload: true
            ),
            generatedRequestIdentifier: "image-icloud",
            originalExportAllowed: false
        )) { error in
            XCTAssertEqual((error as? BridgeRequestValidationError)?.code, "scope_not_granted")
        }

        let metadata = try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(start: "2026-07-01", endExclusive: "2026-07-02", allowIcloudDownload: true),
            generatedRequestIdentifier: "metadata-icloud",
            iCloudDownloadAllowed: true
        )
        XCTAssertTrue(metadata.allowsICloudDownload)
        let image = try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(assetIdentifiers: ["asset-1/L0/001"], representation: .preview, allowIcloudDownload: true),
            generatedRequestIdentifier: "image-icloud",
            originalExportAllowed: false,
            iCloudDownloadAllowed: true
        )
        XCTAssertTrue(image.allowsICloudDownload)
        // Without the flag nothing is downloaded, even for a connection that may.
        let local = try BridgeRequestValidator.imageRequest(
            from: BridgeImageExportAPIRequest(assetIdentifiers: ["asset-1/L0/001"], representation: .preview),
            generatedRequestIdentifier: "image-local",
            originalExportAllowed: false,
            iCloudDownloadAllowed: true
        )
        XCTAssertFalse(local.allowsICloudDownload)
    }

    func testLegacyICloudWireFieldDecodesForExplicitRejection() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let metadata = try decoder.decode(
            BridgeMetadataExportAPIRequest.self,
            from: Data(#"{"start":"2026-07-01","end_exclusive":"2026-07-02","allow_icloud_download":true}"#.utf8)
        )
        XCTAssertEqual(metadata.allowIcloudDownload, true)

        let images = try decoder.decode(
            BridgeImageExportAPIRequest.self,
            from: Data(#"{"asset_identifiers":["asset-1"],"representation":"preview","allow_icloud_download":true}"#.utf8)
        )
        XCTAssertEqual(images.allowIcloudDownload, true)
    }


    func testDateOutsideSessionWindowAndScreenshotConflictAreRejected() throws {
        let cutoff = ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z")!
        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(start: "2026-10-01", endExclusive: "2026-10-15", timeZoneIdentifier: "UTC"),
            generatedRequestIdentifier: "meta-old",
            earliestAllowedDate: cutoff
        )) { error in
            XCTAssertEqual(error as? BridgeRequestValidationError, .dateOutsideSessionWindow)
        }

        XCTAssertThrowsError(try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(
                start: "2026-11-05",
                endExclusive: "2026-11-10",
                excludeScreenshots: true,
                screenshotsOnly: true
            ),
            generatedRequestIdentifier: "meta-conflict"
        )) { error in
            XCTAssertEqual(error as? BridgeRequestValidationError, .conflictingScreenshotFilters)
        }

        let valid = try BridgeRequestValidator.metadataRequest(
            from: BridgeMetadataExportAPIRequest(
                start: "2026-11-05",
                endExclusive: "2026-11-10",
                screenshotsOnly: true
            ),
            generatedRequestIdentifier: "meta-shots",
            includeLocation: false,
            earliestAllowedDate: cutoff
        )
        XCTAssertTrue(valid.screenshotsOnly)
        XCTAssertFalse(valid.includeLocation)
        XCTAssertEqual(valid.earliestAllowedDate, cutoff)
    }

    func testTextSearchRequestValidatesQueriesLimitsAndSessionWindow() throws {
        let cutoff = ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z")!

        XCTAssertThrowsError(try BridgeRequestValidator.textSearchRequest(
            from: BridgeTextSearchAPIRequest(start: "2026-11-05", endExclusive: "2026-11-10"),
            generatedRequestIdentifier: "ocr-empty"
        )) { error in
            XCTAssertEqual(error as? BridgeRequestValidationError, .emptyTextQuery)
        }

        XCTAssertThrowsError(try BridgeRequestValidator.textSearchRequest(
            from: BridgeTextSearchAPIRequest(
                queries: ["a", "b", "c", "d", "e", "f"],
                start: "2026-11-05",
                endExclusive: "2026-11-10"
            ),
            generatedRequestIdentifier: "ocr-too-many"
        )) { error in
            XCTAssertEqual(error as? BridgeRequestValidationError, .tooManyTextQueries(maximum: 5))
        }

        XCTAssertThrowsError(try BridgeRequestValidator.textSearchRequest(
            from: BridgeTextSearchAPIRequest(
                query: "invoice",
                start: "2026-11-05",
                endExclusive: "2026-11-10",
                maximumCandidates: 500
            ),
            generatedRequestIdentifier: "ocr-limit"
        )) { error in
            XCTAssertEqual(error as? BridgeRequestValidationError, .invalidCandidateLimit(maximum: 200))
        }

        // Session window alone bounds text search without explicit start/end dates.
        let bounded = try BridgeRequestValidator.textSearchRequest(
            from: BridgeTextSearchAPIRequest(
                query: "  Invoice ",
                queries: ["invoice", "Receipt"],
                matchMode: .all,
                screenshotsOnly: true,
                maximumCandidates: 50
            ),
            generatedRequestIdentifier: "ocr-ok",
            includeLocation: false,
            earliestAllowedDate: cutoff
        )
        XCTAssertEqual(bounded.queries, ["Invoice", "Receipt"])
        XCTAssertEqual(bounded.matchMode, .all)
        XCTAssertTrue(bounded.screenshotsOnly)
        XCTAssertEqual(bounded.maximumCandidates, 50)
        XCTAssertEqual(bounded.earliestAllowedDate, cutoff)
    }
}
