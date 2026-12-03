import Foundation

enum ImageExportContract {
    static let version = PhotoCourierContract.version
    static let defaultMaximumEdgePixels = 1_600
    static let minimumMaximumEdgePixels = 256
    static let maximumMaximumEdgePixels = 4_096
    static let previewJPEGQuality = 0.82
}

enum PhotoImageRepresentation: String, Codable, CaseIterable, Sendable {
    case preview
    case original
}

struct PhotoImageExportRequest: Equatable, Sendable {
    var requestIdentifier: String
    var assetIdentifiers: [String]
    var representation: PhotoImageRepresentation
    var maximumEdgePixels: Int?
    /// Set while the user has picked photos in the app; other IDs are skipped as `not_selected`.
    var allowedIdentifiers: Set<String>? = nil
    /// Session-level lower bound chosen by the user on the approval card.
    var earliestAllowedDate: Date? = nil
    /// Lets Photos download a photo that is only in iCloud. Off unless the user approved it.
    var allowsICloudDownload = false
}

struct PhotoImageExportItem: Codable, Equatable, Sendable {
    var assetIdentifier: String
    var filename: String
    var originalFilename: String?
    var uniformTypeIdentifier: String?
    var pixelWidth: Int
    var pixelHeight: Int
    var byteCount: Int
    var sha256: String
}

/// A photo the job skipped. The rest of the job still succeeds, so one photo that is only
/// in iCloud no longer throws away every preview made before it.
struct PhotoImageExportFailure: Codable, Equatable, Sendable {
    var assetIdentifier: String
    var code: String
    var message: String
}

struct PhotoImageExportManifest: Codable, Equatable, Sendable {
    struct Request: Codable, Equatable, Sendable {
        var assetIdentifiers: [String]
        var representation: PhotoImageRepresentation
        var maximumEdgePixels: Int?
        var previewQuality: Double?

        init(_ request: PhotoImageExportRequest) {
            assetIdentifiers = request.assetIdentifiers
            representation = request.representation
            maximumEdgePixels = request.maximumEdgePixels
            previewQuality = request.representation == .preview
                ? ImageExportContract.previewJPEGQuality
                : nil
        }
    }

    var contractVersion = ImageExportContract.version
    var requestIdentifier: String
    var status = "succeeded"
    var startedAt: Date
    var completedAt: Date
    var request: Request
    var directoryName: String
    var items: [PhotoImageExportItem]
    var failedItems: [PhotoImageExportFailure] = []
}

struct PhotoImageExportResult: Sendable {
    var requestIdentifier: String
    var directoryURL: URL
    var manifestURL: URL
    var items: [PhotoImageExportItem]
    var failures: [PhotoImageExportFailure] = []
}

enum PhotoImageExportError: LocalizedError {
    case permissionRequired
    case invalidRequestIdentifier
    case missingRequiredArgument(String)
    case invalidArgument(String)
    case duplicateAssetIdentifier
    case originalScopeNotGranted
    case assetNotFound(String)
    case imageDataUnavailable(String)
    case originalResourceUnavailable(String)
    case notSelected(String)
    case outsideSessionWindow(String)
    case iCloudDownloadTimedOut(String)
    case insufficientStorage

    /// Set for errors about one photo, which skip that photo instead of failing the whole job.
    var failedAssetIdentifier: String? {
        switch self {
        case .assetNotFound(let identifier),
             .imageDataUnavailable(let identifier),
             .originalResourceUnavailable(let identifier),
             .notSelected(let identifier),
             .outsideSessionWindow(let identifier),
             .iCloudDownloadTimedOut(let identifier):
            identifier
        default:
            nil
        }
    }

    var code: String {
        switch self {
        case .permissionRequired: "photo_permission_required"
        case .invalidRequestIdentifier: "invalid_request_identifier"
        case .missingRequiredArgument: "missing_required_argument"
        case .invalidArgument: "invalid_argument"
        case .duplicateAssetIdentifier: "duplicate_asset_identifier"
        case .originalScopeNotGranted: "scope_not_granted"
        case .assetNotFound: "asset_not_found"
        case .imageDataUnavailable: "image_data_unavailable"
        case .originalResourceUnavailable: "original_resource_unavailable"
        case .notSelected: "not_selected"
        case .outsideSessionWindow: "outside_session_window"
        case .iCloudDownloadTimedOut: "icloud_download_timed_out"
        case .insufficientStorage: "insufficient_storage"
        }
    }

    var errorDescription: String? {
        switch self {
        case .permissionRequired:
            "Photo access is not enabled and no photos are picked in Photo Courier yet."
        case .invalidRequestIdentifier:
            "Request IDs may contain only letters, digits, dots, underscores, or hyphens, up to 64 characters."
        case .missingRequiredArgument(let argument):
            "Missing required argument: \(argument)."
        case .invalidArgument(let argument):
            "Invalid argument: \(argument)."
        case .duplicateAssetIdentifier:
            "Photo IDs must not repeat."
        case .originalScopeNotGranted:
            "This connection is not allowed to read originals."
        case .assetNotFound(let identifier):
            "Cannot access photo \(identifier). It may be outside the photos the user allowed."
        case .imageDataUnavailable(let identifier):
            "Cannot make a preview of \(identifier). The photo may not be downloaded to this device."
        case .originalResourceUnavailable(let identifier):
            "Cannot read the original of \(identifier). The photo may not be downloaded to this device."
        case .notSelected(let identifier):
            "Photo \(identifier) is not among the photos the user picked in the app."
        case .outsideSessionWindow(let identifier):
            "Photo \(identifier) is older than the date window the user allowed for this session."
        case .iCloudDownloadTimedOut(let identifier):
            "Downloading \(identifier) from iCloud took too long; it was skipped."
        case .insufficientStorage:
            "Not enough free storage on the device to export originals."
        }
    }
}

enum PhotoImageExportValidator {
    static func validate(
        _ request: PhotoImageExportRequest,
        originalExportAllowed: Bool
    ) throws {
        guard AgentContract.isValidRequestIdentifier(request.requestIdentifier) else {
            throw PhotoImageExportError.invalidRequestIdentifier
        }
        guard !request.assetIdentifiers.isEmpty else {
            throw PhotoImageExportError.missingRequiredArgument("at least one photo ID")
        }
        guard Set(request.assetIdentifiers).count == request.assetIdentifiers.count else {
            throw PhotoImageExportError.duplicateAssetIdentifier
        }
        switch request.representation {
        case .preview:
            guard let maximumEdgePixels = request.maximumEdgePixels,
                  ImageExportContract.minimumMaximumEdgePixels...ImageExportContract.maximumMaximumEdgePixels ~= maximumEdgePixels
            else {
                throw PhotoImageExportError.invalidArgument("maximum_edge_pixels is out of range")
            }
        case .original:
            guard request.maximumEdgePixels == nil else {
                throw PhotoImageExportError.invalidArgument("maximum_edge_pixels cannot be set for originals")
            }
            guard originalExportAllowed else {
                throw PhotoImageExportError.originalScopeNotGranted
            }
        }
    }
}
