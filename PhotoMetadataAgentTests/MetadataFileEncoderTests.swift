import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class MetadataFileEncoderTests: XCTestCase {
    func testJSONLinesUsesStableSnakeCaseSchema() throws {
        let data = try MetadataFileEncoder().encode([fixture()], format: .jsonl)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(text.hasSuffix("\n"))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.dropLast().utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["schema_version"] as? Int, 1)
        XCTAssertEqual(object["camera_model"] as? String, "iPhone 16 Pro")
        XCTAssertEqual(try XCTUnwrap(object["latitude"] as? Double), 5.9804, accuracy: 0.000_001)
    }

    func testCSVQuotesFilenameAndRawMetadata() throws {
        var record = fixture()
        record.filename = "IMG,\"0001\".HEIC"
        let data = try MetadataFileEncoder().encode([record], format: .csv)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(text.contains("\"IMG,\"\"0001\"\".HEIC\""))
        XCTAssertTrue(text.contains("raw_metadata_json"))
        XCTAssertTrue(text.hasSuffix("\r\n"))
    }

    func testIncrementalEncodingExactlyMatchesBatchEncoding() throws {
        var second = fixture()
        second.assetIdentifier = "asset-2"
        second.filename = "IMG,0002.HEIC"
        let records = [fixture(), second]
        let encoder = MetadataFileEncoder()

        for format in ExportFormat.allCases {
            var incremental = try encoder.headerData(for: format)
            for record in records {
                incremental.append(try encoder.recordData(record, format: format))
            }
            XCTAssertEqual(incremental, try encoder.encode(records, format: format))
        }
    }

    func testAgentContractAcceptsOnlyFileSafeRequestIdentifiers() {
        XCTAssertTrue(AgentContract.isValidRequestIdentifier("sabah-2026.v1"))
        XCTAssertFalse(AgentContract.isValidRequestIdentifier("../escape"))
        XCTAssertFalse(AgentContract.isValidRequestIdentifier("has spaces"))
        XCTAssertFalse(AgentContract.isValidRequestIdentifier(String(repeating: "a", count: 65)))
    }

    func testImageManifestRoundTripsWithStableContractVersion() throws {
        let request = PhotoImageExportRequest(
            requestIdentifier: "sabah-preview-v1",
            assetIdentifiers: ["asset-1/L0/001"],
            representation: .preview,
            maximumEdgePixels: 1_600
        )
        let item = PhotoImageExportItem(
            assetIdentifier: request.assetIdentifiers[0],
            filename: "images/0001.jpg",
            originalFilename: "IMG_0001.HEIC",
            uniformTypeIdentifier: "public.jpeg",
            pixelWidth: 1_600,
            pixelHeight: 1_200,
            byteCount: 456,
            sha256: String(repeating: "b", count: 64)
        )
        let manifest = PhotoImageExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: Date(timeIntervalSince1970: 90),
            completedAt: Date(timeIntervalSince1970: 100),
            request: .init(request),
            directoryName: "photo-images-sabah-preview-v1",
            items: [item]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(manifest)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(PhotoImageExportManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.contractVersion, PhotoCourierContract.version)
    }

    func testManifestRoundTripsWithStableContractVersion() throws {
        let request = PhotoExportRequest(
            requestIdentifier: "sabah-2026-v1",
            startDate: Date(timeIntervalSince1970: 100),
            endDateExclusive: Date(timeIntervalSince1970: 200),
            timeZoneIdentifier: "Asia/Singapore",
            format: .jsonl,
            includeExtendedMetadata: true
        )
        let manifest = PhotoExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: Date(timeIntervalSince1970: 90),
            completedAt: Date(timeIntervalSince1970: 210),
            request: .init(request),
            output: .init(
                filename: "photo-metadata-sabah-2026-v1.jsonl",
                byteCount: 123,
                sha256: String(repeating: "a", count: 64),
                exportedCount: 10,
                gpsCount: 9,
                skippedExtendedMetadataCount: 0
            )
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(manifest)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(PhotoExportManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.contractVersion, PhotoCourierContract.version)
    }

    private func fixture() -> PhotoMetadataRecord {
        PhotoMetadataRecord(
            assetIdentifier: "asset-1",
            filename: "IMG_0001.HEIC",
            uniformTypeIdentifier: "public.heic",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            modificationDate: nil,
            pixelWidth: 4_032,
            pixelHeight: 3_024,
            isFavorite: false,
            isHidden: false,
            mediaSubtypes: 0,
            sourceType: 1,
            latitude: 5.9804,
            longitude: 116.0735,
            altitude: 12,
            horizontalAccuracy: 4,
            cameraMake: "Apple",
            cameraModel: "iPhone 16 Pro",
            lensModel: "iPhone 16 Pro back triple camera",
            software: "Photos",
            dateTimeOriginal: "2026:08:01 12:00:00",
            exposureTimeSeconds: 0.01,
            fNumber: 1.78,
            isoSpeed: 80,
            focalLengthMM: 6.8,
            focalLength35MM: 24,
            exposureBiasEV: 0,
            orientation: 1,
            rawMetadata: .object(["{TIFF}": .object(["Make": .string("Apple")])])
        )
    }
}
