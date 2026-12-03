import Foundation

struct MetadataFileEncoder: Sendable {
    func encode(_ records: [PhotoMetadataRecord], format: ExportFormat) throws -> Data {
        var output = try headerData(for: format)
        for record in records {
            output.append(try recordData(record, format: format))
        }
        return output
    }

    func headerData(for format: ExportFormat) throws -> Data {
        switch format {
        case .jsonl:
            Data()
        case .csv:
            Data((columns.map(\.0).map(csvEscape).joined(separator: ",") + "\r\n").utf8)
        }
    }

    func recordData(_ record: PhotoMetadataRecord, format: ExportFormat) throws -> Data {
        switch format {
        case .jsonl:
            var data = try makeJSONEncoder().encode(record)
            data.append(0x0a)
            return data
        case .csv:
            let row = try columns.map { try csvEscape($0.1(record)) }.joined(separator: ",")
            return Data((row + "\r\n").utf8)
        }
    }

    private var columns: [(String, (PhotoMetadataRecord) throws -> String)] {
        [
            ("schema_version", { String($0.schemaVersion) }),
            ("asset_identifier", { $0.assetIdentifier }),
            ("filename", { $0.filename ?? "" }),
            ("uniform_type_identifier", { $0.uniformTypeIdentifier ?? "" }),
            ("creation_date", { iso8601($0.creationDate) }),
            ("modification_date", { iso8601($0.modificationDate) }),
            ("pixel_width", { String($0.pixelWidth) }),
            ("pixel_height", { String($0.pixelHeight) }),
            ("is_favorite", { String($0.isFavorite) }),
            ("is_hidden", { String($0.isHidden) }),
            ("media_subtypes", { String($0.mediaSubtypes) }),
            ("source_type", { String($0.sourceType) }),
            ("latitude", { optional($0.latitude) }),
            ("longitude", { optional($0.longitude) }),
            ("altitude", { optional($0.altitude) }),
            ("horizontal_accuracy", { optional($0.horizontalAccuracy) }),
            ("camera_make", { $0.cameraMake ?? "" }),
            ("camera_model", { $0.cameraModel ?? "" }),
            ("lens_model", { $0.lensModel ?? "" }),
            ("software", { $0.software ?? "" }),
            ("date_time_original", { $0.dateTimeOriginal ?? "" }),
            ("exposure_time_seconds", { optional($0.exposureTimeSeconds) }),
            ("f_number", { optional($0.fNumber) }),
            ("iso_speed", { optional($0.isoSpeed) }),
            ("focal_length_mm", { optional($0.focalLengthMM) }),
            ("focal_length_35mm", { optional($0.focalLength35MM) }),
            ("exposure_bias_ev", { optional($0.exposureBiasEV) }),
            ("orientation", { $0.orientation.map(String.init) ?? "" }),
            ("raw_metadata_json", { try rawMetadataJSON($0.rawMetadata) }),
            ("on_device", { $0.onDevice.map(String.init) ?? "" }),
        ]
    }

    private func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private func rawMetadataJSON(_ value: JSONValue?) throws -> String {
        guard let value else { return "" }
        guard let result = String(data: try makeJSONEncoder().encode(value), encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return result
    }

    private func csvEscape(_ value: String) -> String {
        guard value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") else {
            return value
        }
        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

private func iso8601(_ date: Date?) -> String {
    guard let date else { return "" }
    return ISO8601DateFormatter().string(from: date)
}

private func optional<T>(_ value: T?) -> String {
    value.map(String.init(describing:)) ?? ""
}
