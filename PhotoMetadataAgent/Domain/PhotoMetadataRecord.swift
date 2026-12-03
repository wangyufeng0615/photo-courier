import Foundation

struct PhotoMetadataRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion = currentSchemaVersion
    var assetIdentifier: String
    var filename: String?
    var uniformTypeIdentifier: String?
    var creationDate: Date?
    var modificationDate: Date?
    var pixelWidth: Int
    var pixelHeight: Int
    var isFavorite: Bool
    var isHidden: Bool
    var mediaSubtypes: UInt
    var sourceType: UInt

    var latitude: Double?
    var longitude: Double?
    var altitude: Double?
    var horizontalAccuracy: Double?

    var cameraMake: String?
    var cameraModel: String?
    var lensModel: String?
    var software: String?
    var dateTimeOriginal: String?
    var exposureTimeSeconds: Double?
    var fNumber: Double?
    var isoSpeed: Double?
    var focalLengthMM: Double?
    var focalLength35MM: Double?
    var exposureBiasEV: Double?
    var orientation: Int?
    var rawMetadata: JSONValue?
    /// Only set when extended metadata was requested: true when the photo's data is on this
    /// device, false when it is only in iCloud (previews and originals of it will be skipped).
    var onDevice: Bool?
    /// Short on-device OCR text snippets that matched a text search query. Nil for regular metadata exports.
    var matchedTextSnippets: [String]? = nil
}

struct ExtendedImageMetadata: Sendable {
    var uniformTypeIdentifier: String?
    var cameraMake: String?
    var cameraModel: String?
    var lensModel: String?
    var software: String?
    var dateTimeOriginal: String?
    var exposureTimeSeconds: Double?
    var fNumber: Double?
    var isoSpeed: Double?
    var focalLengthMM: Double?
    var focalLength35MM: Double?
    var exposureBiasEV: Double?
    var orientation: Int?
    var rawMetadata: JSONValue?
}

enum ExportFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case jsonl
    case csv

    var id: Self { self }

    var displayName: String {
        switch self {
        case .jsonl: "JSONL (for AI)"
        case .csv: "CSV (for spreadsheets)"
        }
    }

    var fileExtension: String { rawValue }
}

enum TextSearchMatchMode: String, Codable, CaseIterable, Sendable {
    case any
    case all
}

struct PhotoExportRequest: Equatable, Sendable {
    var requestIdentifier: String = UUID().uuidString.lowercased()
    /// Both nil only when the request is bounded some other way: an album, or the photos the
    /// user picked in the app.
    var startDate: Date?
    var endDateExclusive: Date?
    var timeZoneIdentifier: String = TimeZone.autoupdatingCurrent.identifier
    var format: ExportFormat
    var includeExtendedMetadata: Bool
    var albumIdentifier: String? = nil
    var favoritesOnly = false
    var excludeScreenshots = false
    var screenshotsOnly = false
    /// Location fields (GPS coordinates and EXIF GPS dictionary) are omitted unless explicitly granted.
    var includeLocation = false
    /// Session-level lower bound chosen by the user on the approval card.
    var earliestAllowedDate: Date? = nil
    /// Set while the user has picked photos in the app: nothing outside it is returned.
    var restrictedToIdentifiers: [String]? = nil
    /// Extended metadata may ask iOS to download a photo that is only in iCloud.
    var allowsICloudDownload = false
}

struct PhotoTextSearchRequest: Equatable, Sendable {
    var requestIdentifier: String = UUID().uuidString.lowercased()
    var queries: [String]
    var matchMode: TextSearchMatchMode = .any
    var startDate: Date?
    var endDateExclusive: Date?
    var timeZoneIdentifier: String = TimeZone.autoupdatingCurrent.identifier
    var albumIdentifier: String? = nil
    var favoritesOnly = false
    var screenshotsOnly = false
    var excludeScreenshots = false
    var includeLocation = false
    var earliestAllowedDate: Date? = nil
    var restrictedToIdentifiers: [String]? = nil
    var allowsICloudDownload = false
    var maximumCandidates: Int = LocalBridgeContract.maximumTextSearchCandidates
    var includeSnippets = true
}

struct PhotoExportResult: Sendable {
    var requestIdentifier: String
    var fileURL: URL
    var manifestURL: URL
    var exportedCount: Int
    var gpsCount: Int
    var skippedExtendedMetadataCount: Int
    var byteCount: Int
    var sha256: String
    var scannedCount: Int? = nil
    var truncated: Bool? = nil
}

enum PhotoExportError: LocalizedError {
    case permissionRequired
    case invalidDateRange
    case invalidRequestIdentifier
    case missingRequiredArgument(String)
    case invalidArgument(String)
    case noPhotos
    case imageDataUnavailable
    case insufficientStorage
    case albumNotFound

    var code: String {
        switch self {
        case .permissionRequired: "photo_permission_required"
        case .invalidDateRange: "invalid_date_range"
        case .invalidRequestIdentifier: "invalid_request_identifier"
        case .missingRequiredArgument: "missing_required_argument"
        case .invalidArgument: "invalid_argument"
        case .noPhotos: "no_photos"
        case .imageDataUnavailable: "image_data_unavailable"
        case .insufficientStorage: "insufficient_storage"
        case .albumNotFound: "album_not_found"
        }
    }

    var errorDescription: String? {
        switch self {
        case .albumNotFound:
            "No such album, or it is outside the photos the user allowed. List albums with GET /v1/albums."
        case .permissionRequired:
            "Photo access is not enabled and no photos are picked in Photo Courier yet. Ask the user to pick photos in the app or allow library access."
        case .invalidDateRange:
            "The end must be later than the start."
        case .invalidRequestIdentifier:
            "Request IDs may contain only letters, digits, dots, underscores, or hyphens, up to 64 characters."
        case .missingRequiredArgument(let argument):
            "Missing required argument: \(argument)."
        case .invalidArgument(let argument):
            "Invalid argument: \(argument)."
        case .noPhotos:
            "No accessible photos match that request."
        case .imageDataUnavailable:
            "Cannot read the photo data; the photo may not be downloaded to this device."
        case .insufficientStorage:
            "Not enough free storage on the device to export metadata."
        }
    }
}
