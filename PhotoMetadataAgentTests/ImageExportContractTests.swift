import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class ImageExportContractTests: XCTestCase {
    func testValidatorAllowsPreviewAndRequiresSessionScopeForOriginal() throws {
        let preview = request(representation: .preview)
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(preview, originalExportAllowed: false))

        let original = request(representation: .original)
        XCTAssertThrowsError(
            try PhotoImageExportValidator.validate(original, originalExportAllowed: false)
        ) { error in
            XCTAssertEqual((error as? PhotoImageExportError)?.code, "scope_not_granted")
        }
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(original, originalExportAllowed: true))
    }

    func testValidatorRejectsEmptyAndDuplicateIdentifiersButAllowsLargeBatches() throws {
        var empty = request(representation: .preview)
        empty.assetIdentifiers = []
        assertValidationError("missing_required_argument", request: empty)

        var duplicate = request(representation: .preview)
        duplicate.assetIdentifiers = ["asset-1", "asset-1"]
        assertValidationError("duplicate_asset_identifier", request: duplicate)

        var previews = request(representation: .preview)
        previews.assetIdentifiers = (1...1_000).map { "preview-\($0)" }
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(previews, originalExportAllowed: false))

        var originals = request(representation: .original)
        originals.assetIdentifiers = (1...1_000).map { "original-\($0)" }
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(originals, originalExportAllowed: true))
    }

    func testValidatorEnforcesPreviewDimensionsAndOriginalShape() throws {
        var minimum = request(representation: .preview)
        minimum.maximumEdgePixels = ImageExportContract.minimumMaximumEdgePixels
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(minimum, originalExportAllowed: false))

        var maximum = request(representation: .preview)
        maximum.maximumEdgePixels = ImageExportContract.maximumMaximumEdgePixels
        XCTAssertNoThrow(try PhotoImageExportValidator.validate(maximum, originalExportAllowed: false))

        var tooSmall = minimum
        tooSmall.maximumEdgePixels = ImageExportContract.minimumMaximumEdgePixels - 1
        assertValidationError("invalid_argument", request: tooSmall)

        var tooLarge = maximum
        tooLarge.maximumEdgePixels = ImageExportContract.maximumMaximumEdgePixels + 1
        assertValidationError("invalid_argument", request: tooLarge)

        var originalWithPreviewSize = request(representation: .original)
        originalWithPreviewSize.maximumEdgePixels = 1_600
        assertValidationError(
            "invalid_argument",
            request: originalWithPreviewSize,
            originalExportAllowed: true
        )
    }

    func testDiskSpaceFailuresHaveOneStableAgentErrorCode() {
        XCTAssertEqual(PhotoExportError.insufficientStorage.code, "insufficient_storage")
        XCTAssertEqual(PhotoImageExportError.insufficientStorage.code, "insufficient_storage")
    }

    private func request(representation: PhotoImageRepresentation) -> PhotoImageExportRequest {
        PhotoImageExportRequest(
            requestIdentifier: "request-1",
            assetIdentifiers: ["asset-1/L0/001"],
            representation: representation,
            maximumEdgePixels: representation == .preview ? 1_600 : nil
        )
    }

    private func assertValidationError(
        _ expectedCode: String,
        request: PhotoImageExportRequest,
        originalExportAllowed: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try PhotoImageExportValidator.validate(
                request,
                originalExportAllowed: originalExportAllowed
            ),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                (error as? PhotoImageExportError)?.code,
                expectedCode,
                file: file,
                line: line
            )
        }
    }
}
