import Foundation

enum PhotoCourierContract {
    static let version = "photo-courier/1.0"
    static let openAPIVersion = "1.1.0"
}

enum AgentContract {
    static let version = PhotoCourierContract.version
    static let maximumRequestIdentifierLength = 64

    static func isValidRequestIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maximumRequestIdentifierLength else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "."
        }
    }
}

struct PhotoExportManifest: Codable, Equatable, Sendable {
    struct Request: Codable, Equatable, Sendable {
        var startDate: Date?
        var endDateExclusive: Date?
        var timeZoneIdentifier: String
        var format: ExportFormat
        var includeExtendedMetadata: Bool
        var albumIdentifier: String?
        var favoritesOnly: Bool
        var excludeScreenshots: Bool
        var screenshotsOnly: Bool? = nil
        var includeLocation: Bool? = nil
        var earliestAllowedDate: Date? = nil
        /// True when only the photos the user picked in the app were considered.
        var userSelectionOnly: Bool
        /// Set for on-device text search jobs.
        var textQueries: [String]? = nil
        var textMatchMode: TextSearchMatchMode? = nil

        init(_ request: PhotoExportRequest) {
            startDate = request.startDate
            endDateExclusive = request.endDateExclusive
            timeZoneIdentifier = request.timeZoneIdentifier
            format = request.format
            includeExtendedMetadata = request.includeExtendedMetadata
            albumIdentifier = request.albumIdentifier
            favoritesOnly = request.favoritesOnly
            excludeScreenshots = request.excludeScreenshots
            screenshotsOnly = request.screenshotsOnly ? true : nil
            includeLocation = request.includeLocation
            earliestAllowedDate = request.earliestAllowedDate
            userSelectionOnly = request.restrictedToIdentifiers != nil
        }

        init(_ request: PhotoTextSearchRequest) {
            startDate = request.startDate
            endDateExclusive = request.endDateExclusive
            timeZoneIdentifier = request.timeZoneIdentifier
            format = .jsonl
            includeExtendedMetadata = false
            albumIdentifier = request.albumIdentifier
            favoritesOnly = request.favoritesOnly
            excludeScreenshots = request.excludeScreenshots
            screenshotsOnly = request.screenshotsOnly ? true : nil
            includeLocation = request.includeLocation
            earliestAllowedDate = request.earliestAllowedDate
            userSelectionOnly = request.restrictedToIdentifiers != nil
            textQueries = request.queries
            textMatchMode = request.matchMode
        }
    }

    struct Output: Codable, Equatable, Sendable {
        var filename: String
        var byteCount: Int
        var sha256: String
        var exportedCount: Int
        var gpsCount: Int
        var skippedExtendedMetadataCount: Int
        var scannedCount: Int? = nil
        var truncated: Bool? = nil
    }

    var contractVersion = AgentContract.version
    var requestIdentifier: String
    var recordSchemaVersion = PhotoMetadataRecord.currentSchemaVersion
    var status = "succeeded"
    var startedAt: Date
    var completedAt: Date
    var request: Request
    var output: Output
}
