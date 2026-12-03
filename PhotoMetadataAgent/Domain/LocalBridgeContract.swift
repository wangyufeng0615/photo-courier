import Foundation

enum LocalBridgeContract {
    static let version = PhotoCourierContract.version
    static let bonjourType = "_photocourier._tcp"
    /// Keeps a copied endpoint usable across launches; the listener falls back to
    /// any free port when it is taken, and Bonjour still finds the new one.
    static let preferredPort: UInt16 = 52_846
    static let maximumRequestBodyBytes = 512 * 1_024
    static let maximumHeaderBytes = 32 * 1_024
    static let maximumHeaderCount = 100
    static let maximumDateRangeDays = 366
    static let pairingLifetime: TimeInterval = 120
    /// After this long with no agent request or user action, the screen may auto-lock again,
    /// and locking ends the session.
    static let idleLockDelay: TimeInterval = 300
    static let approvedPairingDeliveryLifetime: TimeInterval = 30
    static let maximumPendingPairings = 5
    static let maximumRecentActivities = 20
    static let maximumClientNameLength = 60
    static let maximumClientVersionLength = 100
    static let maximumJobsPerSession = 50
    static let requestTimeout: TimeInterval = 20
    static let responseIdleTimeout: TimeInterval = 30
    /// Any original export or any preview export above this photo count requires an explicit
    /// second confirmation on the device before files are prepared.
    static let previewConfirmationThreshold = 20
    static let maximumTextSearchCandidates = 200
    static let maximumTextSearchQueries = 5
    static let maximumTextSearchQueryLength = 120
    static let textSearchSnippetLength = 120
}

enum BridgeDateWindow: String, Codable, CaseIterable, Sendable, Identifiable {
    case last7Days = "last_7_days"
    case last30Days = "last_30_days"
    case allAllowed = "all_allowed"

    var id: Self { self }

    var days: Int? {
        switch self {
        case .last7Days: 7
        case .last30Days: 30
        case .allAllowed: nil
        }
    }

    /// Lower bound (inclusive) for photo creation dates allowed under this window.
    func earliestDate(relativeTo now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Date? {
        guard let days else { return nil }
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -days, to: startOfToday)
    }
}

struct BridgePendingPairing: Identifiable, Equatable, Sendable {
    var id: UUID
    var clientName: String
    var clientVersion: String?
    var remoteAddress: String
    var requestedAt: Date
    var expiresAt: Date
    var requestedScopes: Set<BridgeAccessScope>
}

struct BridgePendingConfirmation: Identifiable, Equatable, Sendable {
    var id: UUID
    var clientName: String
    var representation: PhotoImageRepresentation
    var photoCount: Int
    var requestedAt: Date
}

enum BridgeAccessScope: String, Codable, CaseIterable, Sendable {
    case metadata
    /// GPS coordinates and EXIF GPS dictionary. Off unless explicitly granted on the approval card.
    case location
    case preview
    case original
    /// Lets iOS download photos that are only in iCloud. Asked for and approved on its own line.
    case icloud
}

struct BridgeRecentActivity: Identifiable, Equatable, Sendable {
    enum Outcome: String, Sendable {
        case idle
        case pending
        case succeeded
        case failed
        case denied
    }

    var id: UUID
    var timestamp: Date
    var clientName: String
    var summary: String
    var outcome: Outcome
    /// Photos this request actually delivered, so the read history can show which ones.
    /// Kept in memory only and cleared with the rest of the history.
    var assetIdentifiers: [String] = []
}

/// What the home screen shows while an agent is working, so the user knows whether leaving
/// now would interrupt it. "Finished" means the server finished sending every file; the app
/// cannot know whether the agent will ask for more.
struct BridgeTransferStatus: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case awaitingConfirmation
        case findingPhotos
        case scanningText
        case preparing
        case awaitingDownload
        case sending
        case interrupted
        case finished
    }

    var jobIdentifier: UUID
    var kind: BridgeJobKind
    var representation: PhotoImageRepresentation?
    var phase: Phase
    var completed: Int
    var total: Int

    var label: String {
        let fraction = "\(completed.formatted())/\(total.formatted())"
        switch phase {
        case .awaitingConfirmation:
            return String(localized: "Waiting for your OK")
        case .findingPhotos:
            return String(localized: "Looking up photos…")
        case .scanningText:
            return total > 0
                ? String(localized: "Scanning text on device: \(fraction)")
                : String(localized: "Scanning text on device…")
        case .preparing:
            return String(localized: "Preparing photos: \(fraction)")
        case .awaitingDownload:
            if kind == .metadata { return String(localized: "Waiting for photo details to be downloaded") }
            if kind == .textSearch { return String(localized: "Waiting for search results to be downloaded") }
            return completed == 0
                ? String(localized: "Waiting for download: \(fraction)")
                : String(localized: "Sent \(fraction)")
        case .sending:
            if kind == .metadata { return String(localized: "Sending photo details") }
            if kind == .textSearch { return String(localized: "Sending search results") }
            return String(localized: "Sending photos: \(fraction)")
        case .interrupted:
            if kind == .metadata || kind == .textSearch {
                return String(localized: "Photo details transfer interrupted. Some records may have been sent.")
            }
            return String(localized: "Download interrupted: \(fraction) sent")
        case .finished:
            switch (kind, representation) {
            case (.metadata, _): return String(localized: "Shared details of \(total) photos")
            case (.textSearch, _): return String(localized: "Matched \(total) photos by text")
            case (_, .original): return String(localized: "Shared \(total) original photos")
            default: return String(localized: "Shared \(total) photo previews")
            }
        }
    }
}

struct BridgeCapabilitiesResponse: Codable, Equatable, Sendable {
    var contractVersion = LocalBridgeContract.version
    var pairingRequired = true
    var foregroundRequired = true
    var transports = ["https", "bonjour"]
    var maximumDateRangeDays = LocalBridgeContract.maximumDateRangeDays
    var icloudDownloadSupported = true
    var onDeviceTextSearchSupported = true
    var previewConfirmationThreshold = LocalBridgeContract.previewConfirmationThreshold
    var maximumTextSearchCandidates = LocalBridgeContract.maximumTextSearchCandidates
    var defaultPreviewMaximumEdgePixels = ImageExportContract.defaultMaximumEdgePixels
    var availableScopes = BridgeAccessScope.allCases
}

struct BridgePairingCreateRequest: Codable, Equatable, Sendable {
    var clientName: String
    var clientVersion: String?
    var requestedScopes: Set<BridgeAccessScope>
}

struct BridgePairingCreateResponse: Codable, Equatable, Sendable {
    var pairingIdentifier: UUID
    var pollSecret: String
    var statusURL: String
    var expiresInSeconds: Int
}

enum BridgePairingState: String, Codable, Sendable {
    case pending
    case approved
    case denied
    case expired
}

struct BridgePairingPollResponse: Codable, Equatable, Sendable {
    var state: BridgePairingState
    var accessToken: String?
    var expiresWhenAppLeavesForeground: Bool?
    var grantedScopes: [BridgeAccessScope]? = nil
    var dateWindow: BridgeDateWindow? = nil
    var earliestAllowedDate: Date? = nil
}

struct BridgeMetadataExportAPIRequest: Codable, Equatable, Sendable {
    /// Required unless `album_identifier` is given or the user picked photos in the app.
    var start: String? = nil
    var endExclusive: String? = nil
    var timeZoneIdentifier: String? = nil
    var includeExtendedMetadata: Bool? = nil
    var allowIcloudDownload: Bool? = nil
    var albumIdentifier: String? = nil
    var favoritesOnly: Bool? = nil
    var excludeScreenshots: Bool? = nil
    var screenshotsOnly: Bool? = nil
}

struct BridgeTextSearchAPIRequest: Codable, Equatable, Sendable {
    var query: String? = nil
    var queries: [String]? = nil
    var matchMode: TextSearchMatchMode? = nil
    var start: String? = nil
    var endExclusive: String? = nil
    var timeZoneIdentifier: String? = nil
    var albumIdentifier: String? = nil
    var favoritesOnly: Bool? = nil
    var screenshotsOnly: Bool? = nil
    var excludeScreenshots: Bool? = nil
    var allowIcloudDownload: Bool? = nil
    var maximumCandidates: Int? = nil
    var includeSnippets: Bool? = nil
}

struct BridgeAlbumResponse: Codable, Equatable, Sendable {
    var albumIdentifier: String
    var title: String
    var photoCount: Int
}

struct BridgeAlbumsResponse: Codable, Equatable, Sendable {
    var albums: [BridgeAlbumResponse]
}

/// What this connection may do right now; lets an agent check the link without touching photos.
struct BridgeSessionResponse: Codable, Equatable, Sendable {
    var clientName: String
    var scopes: [BridgeAccessScope]
    /// Present while the user has picked photos in the app; only those can be read.
    var selectedPhotoCount: Int?
    var dateWindow: BridgeDateWindow? = nil
    var earliestAllowedDate: Date? = nil
    /// "picked_only", "limited", or "full"
    var libraryAccess: String? = nil
}

struct BridgeImageExportAPIRequest: Codable, Equatable, Sendable {
    var assetIdentifiers: [String]
    var representation: PhotoImageRepresentation
    var maximumEdgePixels: Int?
    var allowIcloudDownload: Bool? = nil
}

enum BridgeJobKind: String, Codable, Sendable {
    case metadata
    case images
    case textSearch = "text_search"
}

enum BridgeJobState: String, Codable, Sendable {
    case queued
    case running
    case succeeded
    case failed
    case cancelled
}

struct BridgeJobFileResponse: Codable, Equatable, Sendable {
    var sequence: Int
    var assetIdentifier: String?
    var filename: String
    var contentType: String
    var byteCount: Int
    var sha256: String
    var downloadURL: String
}

struct BridgeJobFailedItemResponse: Codable, Equatable, Sendable {
    var assetIdentifier: String
    var code: String
    var message: String
}

struct BridgeJobStatusResponse: Codable, Equatable, Sendable {
    var jobIdentifier: UUID
    var kind: BridgeJobKind
    var state: BridgeJobState
    var createdAt: Date
    var completedCount: Int
    var totalCount: Int
    var awaitingConfirmation: Bool? = nil
    var scannedCount: Int? = nil
    var truncated: Bool? = nil
    var resultURL: String?
    var manifestURL: String?
    var files: [BridgeJobFileResponse]?
    /// Image jobs only: photos that were skipped, each with a stable code.
    var failedItems: [BridgeJobFailedItemResponse]?
    var errorCode: String?
    var errorMessage: String?
}

struct BridgeAPIErrorResponse: Codable, Equatable, Sendable {
    struct Detail: Codable, Equatable, Sendable {
        var code: String
        var message: String
    }

    var error: Detail
}

enum BridgeRequestValidationError: LocalizedError, Equatable {
    case invalidDate(String)
    case invalidTimeZone
    case invalidDateRange
    case dateRangeTooLarge(maximumDays: Int)
    case dateOutsideSessionWindow
    case invalidRequestIdentifier
    case iCloudDownloadUnsupported
    case iCloudScopeNotGranted
    case missingDateRange
    case invalidAlbumIdentifier
    case conflictingScreenshotFilters
    case emptyTextQuery
    case invalidTextQuery
    case tooManyTextQueries(maximum: Int)
    case invalidCandidateLimit(maximum: Int)

    var code: String {
        switch self {
        case .invalidDate: "invalid_date"
        case .invalidTimeZone: "invalid_time_zone"
        case .invalidDateRange: "invalid_date_range"
        case .dateRangeTooLarge: "date_range_too_large"
        case .dateOutsideSessionWindow: "date_outside_session_window"
        case .invalidRequestIdentifier: "invalid_request_identifier"
        case .iCloudDownloadUnsupported: "icloud_download_unsupported"
        case .iCloudScopeNotGranted: "scope_not_granted"
        case .missingDateRange: "missing_date_range"
        case .invalidAlbumIdentifier: "invalid_album_identifier"
        case .conflictingScreenshotFilters: "conflicting_screenshot_filters"
        case .emptyTextQuery: "empty_text_query"
        case .invalidTextQuery: "invalid_text_query"
        case .tooManyTextQueries: "too_many_text_queries"
        case .invalidCandidateLimit: "invalid_candidate_limit"
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidDate(let field):
            "\(field) must be a valid YYYY-MM-DD date."
        case .invalidTimeZone:
            "time_zone_identifier is not a valid time zone identifier."
        case .invalidDateRange:
            "end_exclusive must be later than start."
        case .dateRangeTooLarge(let maximumDays):
            "A date range cannot exceed \(maximumDays) days."
        case .dateOutsideSessionWindow:
            "The requested dates are older than the date window the user allowed for this session."
        case .invalidRequestIdentifier:
            "Invalid request_identifier format."
        case .iCloudDownloadUnsupported:
            "This version reads only photos already on this device and does not download from iCloud."
        case .iCloudScopeNotGranted:
            "allow_icloud_download needs the icloud scope. Pair again with requested_scopes including \"icloud\" and ask the user to allow it."
        case .missingDateRange:
            "Give start and end_exclusive, unless album_identifier is set or the user picked photos in the app."
        case .invalidAlbumIdentifier:
            "album_identifier must be a value returned by GET /v1/albums."
        case .conflictingScreenshotFilters:
            "screenshots_only and exclude_screenshots cannot both be true."
        case .emptyTextQuery:
            "Provide query or queries with at least one non-empty search term."
        case .invalidTextQuery:
            "Each text search query must be 1 to \(LocalBridgeContract.maximumTextSearchQueryLength) characters without control characters."
        case .tooManyTextQueries(let maximum):
            "At most \(maximum) text search queries may be given per request."
        case .invalidCandidateLimit(let maximum):
            "maximum_candidates must be between 1 and \(maximum)."
        }
    }
}

enum BridgeRequestValidator {
    static func metadataRequest(
        from input: BridgeMetadataExportAPIRequest,
        generatedRequestIdentifier: String,
        defaultTimeZone: TimeZone = .autoupdatingCurrent,
        restrictedToIdentifiers: [String]? = nil,
        includeLocation: Bool = false,
        earliestAllowedDate: Date? = nil,
        iCloudDownloadAllowed: Bool = false
    ) throws -> PhotoExportRequest {
        guard input.allowIcloudDownload != true || iCloudDownloadAllowed else {
            throw BridgeRequestValidationError.iCloudScopeNotGranted
        }
        guard AgentContract.isValidRequestIdentifier(generatedRequestIdentifier) else {
            throw BridgeRequestValidationError.invalidRequestIdentifier
        }
        guard !(input.screenshotsOnly == true && input.excludeScreenshots == true) else {
            throw BridgeRequestValidationError.conflictingScreenshotFilters
        }

        let (timeZone, start, endExclusive) = try validateDateBounds(
            startText: input.start,
            endText: input.endExclusive,
            timeZoneIdentifier: input.timeZoneIdentifier,
            defaultTimeZone: defaultTimeZone,
            albumIdentifier: input.albumIdentifier,
            restrictedToIdentifiers: restrictedToIdentifiers,
            earliestAllowedDate: earliestAllowedDate,
            allowSessionWindowAsBound: false
        )

        return PhotoExportRequest(
            requestIdentifier: generatedRequestIdentifier,
            startDate: start,
            endDateExclusive: endExclusive,
            timeZoneIdentifier: timeZone.identifier,
            format: .jsonl,
            includeExtendedMetadata: input.includeExtendedMetadata ?? false,
            albumIdentifier: input.albumIdentifier,
            favoritesOnly: input.favoritesOnly ?? false,
            excludeScreenshots: input.excludeScreenshots ?? false,
            screenshotsOnly: input.screenshotsOnly ?? false,
            includeLocation: includeLocation,
            earliestAllowedDate: restrictedToIdentifiers == nil ? earliestAllowedDate : nil,
            restrictedToIdentifiers: restrictedToIdentifiers,
            allowsICloudDownload: input.allowIcloudDownload == true
        )
    }

    static func textSearchRequest(
        from input: BridgeTextSearchAPIRequest,
        generatedRequestIdentifier: String,
        defaultTimeZone: TimeZone = .autoupdatingCurrent,
        restrictedToIdentifiers: [String]? = nil,
        includeLocation: Bool = false,
        earliestAllowedDate: Date? = nil,
        iCloudDownloadAllowed: Bool = false
    ) throws -> PhotoTextSearchRequest {
        guard input.allowIcloudDownload != true || iCloudDownloadAllowed else {
            throw BridgeRequestValidationError.iCloudScopeNotGranted
        }
        guard AgentContract.isValidRequestIdentifier(generatedRequestIdentifier) else {
            throw BridgeRequestValidationError.invalidRequestIdentifier
        }
        guard !(input.screenshotsOnly == true && input.excludeScreenshots == true) else {
            throw BridgeRequestValidationError.conflictingScreenshotFilters
        }

        var rawQueries: [String] = []
        if let single = input.query {
            rawQueries.append(single)
        }
        if let multiple = input.queries {
            rawQueries.append(contentsOf: multiple)
        }
        var seen = Set<String>()
        var normalizedQueries: [String] = []
        for raw in rawQueries {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= LocalBridgeContract.maximumTextSearchQueryLength,
                  trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else {
                throw BridgeRequestValidationError.invalidTextQuery
            }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                normalizedQueries.append(trimmed)
            }
        }
        guard !normalizedQueries.isEmpty else {
            throw BridgeRequestValidationError.emptyTextQuery
        }
        guard normalizedQueries.count <= LocalBridgeContract.maximumTextSearchQueries else {
            throw BridgeRequestValidationError.tooManyTextQueries(
                maximum: LocalBridgeContract.maximumTextSearchQueries
            )
        }

        let maximumCandidates: Int
        if let limit = input.maximumCandidates {
            guard (1...LocalBridgeContract.maximumTextSearchCandidates).contains(limit) else {
                throw BridgeRequestValidationError.invalidCandidateLimit(
                    maximum: LocalBridgeContract.maximumTextSearchCandidates
                )
            }
            maximumCandidates = limit
        } else {
            maximumCandidates = LocalBridgeContract.maximumTextSearchCandidates
        }

        let (timeZone, start, endExclusive) = try validateDateBounds(
            startText: input.start,
            endText: input.endExclusive,
            timeZoneIdentifier: input.timeZoneIdentifier,
            defaultTimeZone: defaultTimeZone,
            albumIdentifier: input.albumIdentifier,
            restrictedToIdentifiers: restrictedToIdentifiers,
            earliestAllowedDate: earliestAllowedDate,
            allowSessionWindowAsBound: true
        )

        return PhotoTextSearchRequest(
            requestIdentifier: generatedRequestIdentifier,
            queries: normalizedQueries,
            matchMode: input.matchMode ?? .any,
            startDate: start,
            endDateExclusive: endExclusive,
            timeZoneIdentifier: timeZone.identifier,
            albumIdentifier: input.albumIdentifier,
            favoritesOnly: input.favoritesOnly ?? false,
            screenshotsOnly: input.screenshotsOnly ?? false,
            excludeScreenshots: input.excludeScreenshots ?? false,
            includeLocation: includeLocation,
            earliestAllowedDate: restrictedToIdentifiers == nil ? earliestAllowedDate : nil,
            restrictedToIdentifiers: restrictedToIdentifiers,
            allowsICloudDownload: input.allowIcloudDownload == true,
            maximumCandidates: maximumCandidates,
            includeSnippets: input.includeSnippets ?? true
        )
    }

    static func imageRequest(
        from input: BridgeImageExportAPIRequest,
        generatedRequestIdentifier: String,
        originalExportAllowed: Bool,
        earliestAllowedDate: Date? = nil,
        iCloudDownloadAllowed: Bool = false
    ) throws -> PhotoImageExportRequest {
        guard input.allowIcloudDownload != true || iCloudDownloadAllowed else {
            throw BridgeRequestValidationError.iCloudScopeNotGranted
        }
        guard AgentContract.isValidRequestIdentifier(generatedRequestIdentifier) else {
            throw BridgeRequestValidationError.invalidRequestIdentifier
        }
        let request = PhotoImageExportRequest(
            requestIdentifier: generatedRequestIdentifier,
            assetIdentifiers: input.assetIdentifiers,
            representation: input.representation,
            maximumEdgePixels: input.representation == .preview
                ? input.maximumEdgePixels ?? ImageExportContract.defaultMaximumEdgePixels
                : input.maximumEdgePixels,
            earliestAllowedDate: earliestAllowedDate,
            allowsICloudDownload: input.allowIcloudDownload == true
        )
        try PhotoImageExportValidator.validate(
            request,
            originalExportAllowed: originalExportAllowed
        )
        return request
    }

    private static func validateDateBounds(
        startText: String?,
        endText: String?,
        timeZoneIdentifier: String?,
        defaultTimeZone: TimeZone,
        albumIdentifier: String?,
        restrictedToIdentifiers: [String]?,
        earliestAllowedDate: Date?,
        allowSessionWindowAsBound: Bool
    ) throws -> (TimeZone, Date?, Date?) {
        let timeZone: TimeZone
        if let identifier = timeZoneIdentifier {
            guard let value = TimeZone(identifier: identifier) else {
                throw BridgeRequestValidationError.invalidTimeZone
            }
            timeZone = value
        } else {
            timeZone = defaultTimeZone
        }

        var start: Date?
        var endExclusive: Date?
        switch (startText, endText) {
        case (let startValue?, let endValue?):
            let startDate = try parseLocalDate(startValue, field: "start", timeZone: timeZone)
            let endDate = try parseLocalDate(endValue, field: "end_exclusive", timeZone: timeZone)
            guard endDate > startDate else {
                throw BridgeRequestValidationError.invalidDateRange
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let dayCount = calendar.dateComponents([.day], from: startDate, to: endDate).day ?? 0
            guard dayCount <= LocalBridgeContract.maximumDateRangeDays else {
                throw BridgeRequestValidationError.dateRangeTooLarge(
                    maximumDays: LocalBridgeContract.maximumDateRangeDays
                )
            }
            if restrictedToIdentifiers == nil, let earliest = earliestAllowedDate, endDate <= earliest {
                throw BridgeRequestValidationError.dateOutsideSessionWindow
            }
            start = startDate
            endExclusive = endDate
        case (nil, nil):
            let boundedByWindow = allowSessionWindowAsBound && earliestAllowedDate != nil
            guard albumIdentifier != nil || restrictedToIdentifiers != nil || boundedByWindow else {
                throw BridgeRequestValidationError.missingDateRange
            }
        case (nil, _):
            throw BridgeRequestValidationError.invalidDate("start")
        case (_, nil):
            throw BridgeRequestValidationError.invalidDate("end_exclusive")
        }
        if let album = albumIdentifier, album.isEmpty || album.count > 200 {
            throw BridgeRequestValidationError.invalidAlbumIdentifier
        }
        return (timeZone, start, endExclusive)
    }

    private static func parseLocalDate(
        _ value: String,
        field: String,
        timeZone: TimeZone
    ) throws -> Date {
        guard value.count == 10 else {
            throw BridgeRequestValidationError.invalidDate(field)
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else {
            throw BridgeRequestValidationError.invalidDate(field)
        }
        return date
    }
}

