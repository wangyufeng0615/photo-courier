import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

protocol PhotoMetadataExporting: Sendable {
    func albums() async -> [BridgeAlbumResponse]
    func albums(earliestAllowedDate: Date?) async -> [BridgeAlbumResponse]
    func accessStatus() -> PhotoAccessStatus
    func requestAccess() async -> PhotoAccessStatus
    func export(
        request: PhotoExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult
}

extension PhotoMetadataExporting {
    func albums() async -> [BridgeAlbumResponse] { [] }
    func albums(earliestAllowedDate: Date?) async -> [BridgeAlbumResponse] {
        await albums()
    }
}

extension PhotoMetadataExporter: PhotoMetadataExporting {}

protocol PhotoImageExporting: Sendable {
    func export(
        request: PhotoImageExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoImageExportResult
}

extension PhotoImageExporter: PhotoImageExporting {}

protocol PhotoTextSearching: Sendable {
    func search(
        request: PhotoTextSearchRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult
}

extension OnDeviceTextSearcher: PhotoTextSearching {}

@MainActor
@Observable
final class LocalBridgeController: BridgeAPIBackend {
    private enum ImageDelivery {
        case sending, sent, interrupted
    }

    private struct Job {
        var identifier: UUID
        var ownerIdentifier: UUID
        var clientName: String
        var kind: BridgeJobKind
        var state: BridgeJobState
        var createdAt: Date
        var completedCount: Int
        var totalCount: Int
        var awaitingConfirmation = false
        var scannedCount: Int? = nil
        var truncated: Bool? = nil
        var metadataResult: PhotoExportResult?
        var imageResult: PhotoImageExportResult?
        var imageRepresentation: PhotoImageRepresentation?
        var errorCode: String?
        var errorMessage: String?
        var imageDeliveries: [Int: ImageDelivery] = [:]
    }

    private(set) var serverState: LocalBridgeServerState = .stopped
    private(set) var photoAccessStatus: PhotoAccessStatus
    private(set) var pendingPairings: [BridgePendingPairing] = []
    private(set) var pendingConfirmations: [BridgePendingConfirmation] = []
    private(set) var connectedAgentCount = 0
    private(set) var connectedAgentNames: [String] = []
    private(set) var recentActivities: [BridgeRecentActivity] = []
    private(set) var transfer: BridgeTransferStatus?
    /// Photos the user picked in the app for agents. While non-empty, agents can read nothing
    /// else; it lives only as long as the session.
    private(set) var pickedAssetIdentifiers: [String] = []
    private(set) var isApplicationActive = false
    var userFacingError: String?
    @ObservationIgnored private(set) var lastActivityAt = Date()

    @ObservationIgnored private let metadataExporter: any PhotoMetadataExporting
    @ObservationIgnored private let imageExporter: any PhotoImageExporting
    @ObservationIgnored private let textSearcher: any PhotoTextSearching
    @ObservationIgnored private let pickedStore: PickedPhotoStore
    @ObservationIgnored private let workspace: any ExportWorkspaceProviding
    @ObservationIgnored private let sessionManager: BridgeSessionManager
    @ObservationIgnored private let authenticatedRequestRateLimiter: BridgeRateLimiter
    @ObservationIgnored private let serverConfiguration: LocalBridgeHTTPServer.Configuration
    @ObservationIgnored private var jobs: [UUID: Job] = [:]
    @ObservationIgnored private var jobTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingImageRequests: [UUID: PhotoImageExportRequest] = [:]
    @ObservationIgnored private var claimedResources: Set<URL> = []
    @ObservationIgnored private lazy var server = LocalBridgeHTTPServer(configuration: serverConfiguration) { [weak self] request, context in
        guard let self else {
            return .json(
                BridgeAPIErrorResponse(error: .init(code: "bridge_stopped", message: "Photo Courier has stopped.")),
                status: 503
            )
        }
        return await BridgeAPIRouter().route(request, context: context, backend: self)
    }

    init(
        metadataExporter: any PhotoMetadataExporting = PhotoMetadataExporter.shared,
        imageExporter: any PhotoImageExporting = PhotoImageExporter.shared,
        textSearcher: any PhotoTextSearching = OnDeviceTextSearcher.shared,
        pickedStore: PickedPhotoStore = .shared,
        workspace: any ExportWorkspaceProviding = EphemeralExportManager.shared,
        sessionManager: BridgeSessionManager? = nil,
        authenticatedRequestRateLimiter: BridgeRateLimiter? = nil,
        serverConfiguration: LocalBridgeHTTPServer.Configuration = .production
    ) {
        self.metadataExporter = metadataExporter
        self.imageExporter = imageExporter
        self.textSearcher = textSearcher
        self.pickedStore = pickedStore
        self.workspace = workspace
        self.sessionManager = sessionManager ?? BridgeSessionManager()
        self.authenticatedRequestRateLimiter = authenticatedRequestRateLimiter
            ?? BridgeRateLimiter(limit: 600, interval: 60)
        self.serverConfiguration = serverConfiguration
        photoAccessStatus = metadataExporter.accessStatus()
    }

    var endpointInfo: LocalBridgeEndpointInfo? {
        guard case .ready(let value) = serverState else { return nil }
        return value
    }

    /// The foreground listener runs even without full Photo Library access so users can share
    /// picked photos via the out-of-process PhotosPicker with zero library permission.
    var isReadyForAgents: Bool {
        endpointInfo != nil && isApplicationActive
    }

    func prepare() {
        workspace.endSession()
        pickedStore.clear()
        refreshPhotoAccessStatus()
    }

    /// Agent requests and user actions keep the screen awake; see `idleLockDelay`.
    var hasRecentActivity: Bool {
        Date().timeIntervalSince(lastActivityAt) < LocalBridgeContract.idleLockDelay
    }

    func noteActivity() {
        lastActivityAt = Date()
    }

    func setApplicationActive(_ active: Bool) {
        isApplicationActive = active
        if active {
            noteActivity()
            refreshPhotoAccessStatus()
            startIfEligible()
        } else {
            stopAndRevokeSession()
        }
    }

    func refreshPhotoAccessStatus() {
        let previous = photoAccessStatus
        photoAccessStatus = metadataExporter.accessStatus()
        if previous.canRead && !photoAccessStatus.canRead {
            // Revoking library permission in Settings ends active sessions immediately.
            disconnectAgents()
        }
        if isApplicationActive {
            startIfEligible()
        }
    }

    func requestPhotoAccess() async {
        userFacingError = nil
        photoAccessStatus = await metadataExporter.requestAccess()
        if isApplicationActive {
            startIfEligible()
        }
    }

    func approvePairing(
        _ pairing: BridgePendingPairing,
        grantedScopes: Set<BridgeAccessScope>? = nil,
        dateWindow: BridgeDateWindow = .allAllowed
    ) {
        do {
            noteActivity()
            let effectiveWindow: BridgeDateWindow = pickedAssetIdentifiers.isEmpty ? dateWindow : .allAllowed
            try sessionManager.approvePairing(
                identifier: pairing.id,
                grantedScopes: grantedScopes,
                dateWindow: effectiveWindow
            )
            appendActivity(
                clientName: pairing.clientName,
                summary: String(localized: "Allowed this connection"),
                outcome: .succeeded
            )
            refreshPendingPairings()
        } catch {
            userFacingError = String(localized: "Try again.")
            refreshPendingPairings()
        }
    }

    func denyPairing(_ pairing: BridgePendingPairing) {
        do {
            noteActivity()
            try sessionManager.denyPairing(identifier: pairing.id)
            appendActivity(
                clientName: pairing.clientName,
                summary: String(localized: "Didn't allow this connection"),
                outcome: .denied
            )
            refreshPendingPairings()
        } catch {
            userFacingError = String(localized: "Try again.")
            refreshPendingPairings()
        }
    }

    func approveConfirmation(_ confirmation: BridgePendingConfirmation) {
        noteActivity()
        pendingConfirmations.removeAll { $0.id == confirmation.id }
        guard let request = pendingImageRequests.removeValue(forKey: confirmation.id),
              jobs[confirmation.id] != nil
        else { return }
        updateJob(confirmation.id) {
            $0.awaitingConfirmation = false
        }
        transfer = BridgeTransferStatus(
            jobIdentifier: confirmation.id,
            kind: .images,
            representation: request.representation,
            phase: .preparing,
            completed: 0,
            total: request.assetIdentifiers.count
        )
        updateActivity(
            id: confirmation.id,
            summary: String(localized: "Preparing \(request.assetIdentifiers.count) photos…"),
            outcome: .pending
        )
        jobTasks[confirmation.id] = Task { @MainActor [weak self] in
            await self?.runImageJob(identifier: confirmation.id, request: request)
        }
    }

    func denyConfirmation(_ confirmation: BridgePendingConfirmation) {
        noteActivity()
        pendingConfirmations.removeAll { $0.id == confirmation.id }
        pendingImageRequests.removeValue(forKey: confirmation.id)
        guard jobs[confirmation.id] != nil else { return }
        updateJob(confirmation.id) {
            $0.awaitingConfirmation = false
            $0.state = .failed
            $0.errorCode = "user_denied"
            $0.errorMessage = "The user declined this photo export."
        }
        if transfer?.jobIdentifier == confirmation.id {
            transfer = nil
        }
        updateActivity(
            id: confirmation.id,
            summary: String(localized: "Declined photo export"),
            outcome: .denied
        )
    }

    func setPickedPhotos(_ identifiers: [String]) {
        noteActivity()
        if !identifiers.allSatisfy(PickedPhotoStore.isPickedIdentifier) {
            pickedStore.clear()
        }
        var seen = Set<String>()
        pickedAssetIdentifiers = identifiers.filter { seen.insert($0).inserted }
    }

    func setPickedPayloads(_ payloads: [(data: Data, contentType: UTType?)]) {
        noteActivity()
        do {
            pickedAssetIdentifiers = try pickedStore.replace(with: payloads)
        } catch {
            pickedStore.clear()
            pickedAssetIdentifiers = []
            userFacingError = String(localized: "Try again.")
        }
    }

    func clearPickedPhotos() {
        noteActivity()
        pickedStore.clear()
        pickedAssetIdentifiers = []
    }

    func pickedThumbnail(for identifier: String) -> UIImage? {
        pickedStore.thumbnail(for: identifier)
    }

    func dismissError() {
        userFacingError = nil
    }

    /// The history only lives in memory; clearing it does not touch jobs that are still running.
    func clearActivityHistory() {
        recentActivities.removeAll()
    }

    /// Ends the whole session, so copies left by downloads the failed listener cut off are deleted too.
    func retryLocalNetwork() {
        stopAndRevokeSession()
        userFacingError = nil
        startIfEligible()
    }

    /// Revokes every connected agent, cancels running jobs and active transfers, and wipes
    /// temporary files while keeping the foreground listener ready for a new pairing.
    func disconnectAgents() {
        let disconnectedNames = connectedAgentNames
        noteActivity()
        server.disconnectClients()
        jobTasks.values.forEach { $0.cancel() }
        jobTasks.removeAll(keepingCapacity: false)
        pendingImageRequests.removeAll(keepingCapacity: false)
        jobs.removeAll(keepingCapacity: false)
        claimedResources.removeAll(keepingCapacity: false)
        sessionManager.clear()
        authenticatedRequestRateLimiter.reset()
        pendingPairings = []
        pendingConfirmations = []
        connectedAgentCount = 0
        connectedAgentNames = []
        transfer = nil
        workspace.endSession()
        if !disconnectedNames.isEmpty {
            let name = disconnectedNames.formatted(.list(type: .and))
            appendActivity(
                clientName: name,
                summary: String(localized: "Disconnected"),
                outcome: .denied
            )
        }
        guard isApplicationActive else { return }
        do {
            try workspace.beginSession()
        } catch {
            stopAndRevokeSession()
            serverState = .failed(message: error.localizedDescription)
            userFacingError = String(localized: "Local network is unavailable.")
        }
    }

    func createPairing(
        _ request: BridgePairingCreateRequest,
        context: BridgeRequestContext
    ) throws -> BridgePairingCreateResponse {
        try ensureBridgeAvailable()
        let result = try sessionManager.createPairing(request, context: context)
        noteActivity()
        refreshPendingPairings()
        return result
    }

    func pollPairing(
        identifier: UUID,
        pollSecret: String,
        context: BridgeRequestContext
    ) throws -> BridgePairingPollResponse {
        try ensureBridgeAvailable()
        let result = try sessionManager.pollPairing(
            identifier: identifier,
            pollSecret: pollSecret,
            context: context
        )
        connectedAgentCount = sessionManager.authorizedClientCount
        connectedAgentNames = sessionManager.authorizedClientNames
        // Polling alone is unauthenticated; only a completed approval counts as activity,
        // so a device that keeps polling cannot hold the screen awake.
        if result.state == .approved { noteActivity() }
        refreshPendingPairings()
        return result
    }

    func authorize(token: String, context: BridgeRequestContext) -> BridgeAuthorizedClient? {
        guard isReadyForAgents,
              let client = sessionManager.authorize(token: token, context: context)
        else { return nil }
        noteActivity()
        return client
    }

    func albums(client: BridgeAuthorizedClient) async throws -> BridgeAlbumsResponse {
        try ensureBridgeAvailable()
        try requireScope(.metadata, client: client)
        // Album names would reveal more than the photos the user picked, so none are listed then.
        guard pickedAssetIdentifiers.isEmpty, photoAccessStatus.canRead else {
            return BridgeAlbumsResponse(albums: [])
        }
        let albums = await metadataExporter.albums(earliestAllowedDate: client.earliestAllowedDate)
        try ensureBridgeAvailable()
        guard pickedAssetIdentifiers.isEmpty, photoAccessStatus.canRead else {
            return BridgeAlbumsResponse(albums: [])
        }
        return BridgeAlbumsResponse(albums: albums)
    }

    func session(client: BridgeAuthorizedClient) throws -> BridgeSessionResponse {
        try ensureBridgeAvailable()
        let libraryAccess: String = switch photoAccessStatus {
        case .authorized: "full"
        case .limited: "limited"
        case .notDetermined, .denied: "picked_only"
        }
        let hasPicks = !pickedAssetIdentifiers.isEmpty
        return BridgeSessionResponse(
            clientName: client.displayName,
            scopes: BridgeAccessScope.allCases.filter(client.scopes.contains),
            selectedPhotoCount: hasPicks ? pickedAssetIdentifiers.count : nil,
            dateWindow: hasPicks ? nil : client.dateWindow,
            earliestAllowedDate: hasPicks ? nil : client.earliestAllowedDate,
            libraryAccess: libraryAccess
        )
    }

    func isTokenBoundToAnotherAddress(token: String, context: BridgeRequestContext) -> Bool {
        sessionManager.isTokenBoundToAnotherAddress(token: token, context: context)
    }

    /// Stops a queued or running job of this connection; finished jobs are left as they are.
    func cancelJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse {
        let job = try ownedJob(identifier: identifier, client: client)
        if job.state == .queued || job.state == .running {
            pendingConfirmations.removeAll { $0.id == identifier }
            pendingImageRequests.removeValue(forKey: identifier)
            jobTasks[identifier]?.cancel()
            jobTasks.removeValue(forKey: identifier)
            updateJob(identifier) { $0.awaitingConfirmation = false }
            failJob(identifier, state: .cancelled, code: "cancelled", message: "The request was cancelled.")
        }
        return status(for: try ownedJob(identifier: identifier, client: client))
    }

    func enforceRequestRateLimit(client: BridgeAuthorizedClient) throws {
        guard authenticatedRequestRateLimiter.allow(key: client.identifier.uuidString) else {
            throw BridgeAPIProblem(
                status: 429,
                code: "request_rate_limited",
                message: "Too many requests. Try again later."
            )
        }
    }

    func createMetadataJob(
        _ input: BridgeMetadataExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        try ensureCanCreateJob()
        try ensureHasPhotoSource()
        try requireScope(.metadata, client: client)
        let identifier = UUID()
        let request = try BridgeRequestValidator.metadataRequest(
            from: input,
            generatedRequestIdentifier: generatedRequestIdentifier(prefix: "metadata", identifier: identifier),
            restrictedToIdentifiers: pickedAssetIdentifiers.isEmpty ? nil : pickedAssetIdentifiers,
            includeLocation: client.scopes.contains(.location),
            earliestAllowedDate: pickedAssetIdentifiers.isEmpty ? client.earliestAllowedDate : nil,
            iCloudDownloadAllowed: client.scopes.contains(.icloud)
        )
        let job = Job(
            identifier: identifier,
            ownerIdentifier: client.identifier,
            clientName: client.displayName,
            kind: .metadata,
            state: .queued,
            createdAt: Date(),
            completedCount: 0,
            totalCount: 0
        )
        jobs[identifier] = job
        transfer = BridgeTransferStatus(
            jobIdentifier: identifier, kind: .metadata, phase: .findingPhotos, completed: 0, total: 0
        )
        appendActivity(
            id: identifier,
            clientName: client.displayName,
            summary: String(localized: "Looking up photos…"),
            outcome: .pending
        )
        jobTasks[identifier] = Task { @MainActor [weak self] in
            await self?.runMetadataJob(identifier: identifier, request: request)
        }
        return status(for: job)
    }

    func createTextSearchJob(
        _ input: BridgeTextSearchAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        try ensureCanCreateJob()
        try ensureHasPhotoSource()
        try requireScope(.metadata, client: client)
        let identifier = UUID()
        let request = try BridgeRequestValidator.textSearchRequest(
            from: input,
            generatedRequestIdentifier: generatedRequestIdentifier(prefix: "textsearch", identifier: identifier),
            restrictedToIdentifiers: pickedAssetIdentifiers.isEmpty ? nil : pickedAssetIdentifiers,
            includeLocation: client.scopes.contains(.location),
            earliestAllowedDate: pickedAssetIdentifiers.isEmpty ? client.earliestAllowedDate : nil,
            iCloudDownloadAllowed: client.scopes.contains(.icloud)
        )
        let job = Job(
            identifier: identifier,
            ownerIdentifier: client.identifier,
            clientName: client.displayName,
            kind: .textSearch,
            state: .queued,
            createdAt: Date(),
            completedCount: 0,
            totalCount: 0
        )
        jobs[identifier] = job
        transfer = BridgeTransferStatus(
            jobIdentifier: identifier, kind: .textSearch, phase: .scanningText, completed: 0, total: 0
        )
        appendActivity(
            id: identifier,
            clientName: client.displayName,
            summary: String(localized: "Scanning text on device…"),
            outcome: .pending
        )
        jobTasks[identifier] = Task { @MainActor [weak self] in
            await self?.runTextSearchJob(identifier: identifier, request: request)
        }
        return status(for: job)
    }

    func createImageJob(
        _ input: BridgeImageExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        try ensureCanCreateJob()
        try ensureHasPhotoSource()
        let requiredScope: BridgeAccessScope = input.representation == .preview ? .preview : .original
        try requireScope(requiredScope, client: client)
        let identifier = UUID()
        var request = try BridgeRequestValidator.imageRequest(
            from: input,
            generatedRequestIdentifier: generatedRequestIdentifier(prefix: "images", identifier: identifier),
            originalExportAllowed: client.scopes.contains(.original),
            earliestAllowedDate: pickedAssetIdentifiers.isEmpty ? client.earliestAllowedDate : nil,
            iCloudDownloadAllowed: client.scopes.contains(.icloud)
        )
        if !pickedAssetIdentifiers.isEmpty {
            request.allowedIdentifiers = Set(pickedAssetIdentifiers)
        }

        let needsConfirmation = request.representation == .original
            || request.assetIdentifiers.count > LocalBridgeContract.previewConfirmationThreshold

        let job = Job(
            identifier: identifier,
            ownerIdentifier: client.identifier,
            clientName: client.displayName,
            kind: .images,
            state: .queued,
            createdAt: Date(),
            completedCount: 0,
            totalCount: request.assetIdentifiers.count,
            awaitingConfirmation: needsConfirmation,
            imageRepresentation: request.representation
        )
        jobs[identifier] = job

        if needsConfirmation {
            pendingImageRequests[identifier] = request
            pendingConfirmations.append(BridgePendingConfirmation(
                id: identifier,
                clientName: client.displayName,
                representation: request.representation,
                photoCount: request.assetIdentifiers.count,
                requestedAt: Date()
            ))
            transfer = BridgeTransferStatus(
                jobIdentifier: identifier,
                kind: .images,
                representation: request.representation,
                phase: .awaitingConfirmation,
                completed: 0,
                total: request.assetIdentifiers.count
            )
            let summary = request.representation == .original
                ? String(localized: "Waiting for OK: \(request.assetIdentifiers.count) original photos")
                : String(localized: "Waiting for OK: \(request.assetIdentifiers.count) photo previews")
            appendActivity(
                id: identifier,
                clientName: client.displayName,
                summary: summary,
                outcome: .pending
            )
            return status(for: job)
        }

        transfer = BridgeTransferStatus(
            jobIdentifier: identifier,
            kind: .images,
            representation: request.representation,
            phase: .preparing,
            completed: 0,
            total: request.assetIdentifiers.count
        )
        appendActivity(
            id: identifier,
            clientName: client.displayName,
            summary: String(localized: "Preparing \(request.assetIdentifiers.count) photos…"),
            outcome: .pending
        )
        jobTasks[identifier] = Task { @MainActor [weak self] in
            await self?.runImageJob(identifier: identifier, request: request)
        }
        return status(for: job)
    }

    func jobStatus(
        identifier: UUID,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        status(for: try ownedJob(identifier: identifier, client: client))
    }

    func jobResult(
        identifier: UUID,
        client: BridgeAuthorizedClient
    ) throws -> BridgeDownloadResource {
        let job = try completedOwnedJob(identifier: identifier, client: client)
        guard let result = job.metadataResult else {
            throw BridgeAPIProblem(
                status: 404,
                code: "result_not_available",
                message: "For image jobs, use the download URLs in files."
            )
        }
        let download = try resource(
            url: result.fileURL,
            expectedByteCount: result.byteCount,
            contentType: "application/x-ndjson"
        ) { [weak self] outcome in
            Task { @MainActor [weak self] in
                self?.updateMetadataDeliveryStatus(
                    identifier: identifier,
                    phase: outcome.isComplete ? .finished : .interrupted
                )
            }
        }
        updateMetadataDeliveryStatus(identifier: identifier, phase: .sending)
        return download
    }

    func jobManifest(
        identifier: UUID,
        client: BridgeAuthorizedClient
    ) throws -> BridgeDownloadResource {
        let job = try completedOwnedJob(identifier: identifier, client: client)
        let url = job.metadataResult?.manifestURL ?? job.imageResult?.manifestURL
        guard let url else {
            throw BridgeAPIProblem(status: 404, code: "manifest_not_available", message: "This job has no manifest.")
        }
        let resource = try resource(url: url, contentType: "application/json")
        return resource
    }

    func jobFile(
        identifier: UUID,
        sequence: Int,
        client: BridgeAuthorizedClient
    ) throws -> BridgeDownloadResource {
        let job = try completedOwnedJob(identifier: identifier, client: client)
        guard let result = job.imageResult,
              result.items.indices.contains(sequence - 1)
        else {
            throw BridgeAPIProblem(status: 404, code: "file_not_found", message: "This job has no such image file.")
        }
        let item = result.items[sequence - 1]
        let url = result.directoryURL.appendingPathComponent(item.filename)
        let type = item.uniformTypeIdentifier
            .flatMap(UTType.init)
            .flatMap(\.preferredMIMEType)
            ?? "application/octet-stream"
        let download = try resource(url: url, expectedByteCount: item.byteCount, contentType: type) { [weak self] outcome in
            Task { @MainActor [weak self] in
                self?.recordImageDelivery(identifier: identifier, sequence: sequence, isComplete: outcome.isComplete)
            }
        }
        jobs[identifier]?.imageDeliveries[sequence] = .sending
        updateImageDeliveryStatus(identifier: identifier)
        return download
    }

    private func recordImageDelivery(identifier: UUID, sequence: Int, isComplete: Bool) {
        guard jobs[identifier]?.imageDeliveries[sequence] == .sending else { return }
        jobs[identifier]?.imageDeliveries[sequence] = isComplete ? .sent : .interrupted
        updateImageDeliveryStatus(identifier: identifier)
    }

    private func updateImageDeliveryStatus(identifier: UUID) {
        guard let job = jobs[identifier], let result = job.imageResult else { return }
        let delivered = result.items.enumerated().compactMap { offset, item in
            job.imageDeliveries[offset + 1] == .sent ? item.assetIdentifier : nil
        }
        let phase: BridgeTransferStatus.Phase
        if job.imageDeliveries.values.contains(.sending) {
            phase = .sending
        } else if job.imageDeliveries.values.contains(.interrupted) {
            phase = .interrupted
        } else if delivered.count == result.items.count {
            phase = .finished
        } else {
            phase = .awaitingDownload
        }
        updateDeliveryStatus(
            BridgeTransferStatus(
                jobIdentifier: identifier, kind: .images, representation: job.imageRepresentation,
                phase: phase, completed: delivered.count, total: result.items.count
            ),
            assetIdentifiers: delivered,
            skippedCount: result.failures.count
        )
    }

    private func updateMetadataDeliveryStatus(identifier: UUID, phase: BridgeTransferStatus.Phase) {
        guard let job = jobs[identifier], let result = job.metadataResult else { return }
        updateDeliveryStatus(BridgeTransferStatus(
            jobIdentifier: identifier, kind: job.kind, phase: phase,
            completed: phase == .finished ? result.exportedCount : 0, total: result.exportedCount
        ))
    }

    private func updateDeliveryStatus(
        _ status: BridgeTransferStatus,
        assetIdentifiers: [String] = [],
        skippedCount: Int = 0
    ) {
        if transfer?.jobIdentifier == status.jobIdentifier {
            transfer = status
        }
        var summary = status.label
        if skippedCount > 0 {
            summary += String(localized: "; skipped \(skippedCount) unavailable photos")
        }
        let outcome: BridgeRecentActivity.Outcome
        switch status.phase {
        case .awaitingDownload: outcome = .idle
        case .finished: outcome = .succeeded
        case .interrupted: outcome = .failed
        default: outcome = .pending
        }
        updateActivity(id: status.jobIdentifier, summary: summary, outcome: outcome, assetIdentifiers: assetIdentifiers)
    }

    private func startIfEligible() {
        guard isApplicationActive else { return }
        guard case .stopped = serverState else { return }
        do {
            try workspace.beginSession()
            try server.start { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.serverState = state
                    if case .failed = state {
                        self?.userFacingError = String(localized: "Local network is unavailable.")
                    }
                }
            }
        } catch {
            workspace.endSession()
            serverState = .failed(message: error.localizedDescription)
            userFacingError = String(localized: "Local network is unavailable.")
        }
    }

    private func stopAndRevokeSession() {
        server.stop()
        serverState = .stopped
        jobTasks.values.forEach { $0.cancel() }
        jobTasks.removeAll(keepingCapacity: false)
        pendingImageRequests.removeAll(keepingCapacity: false)
        jobs.removeAll(keepingCapacity: false)
        claimedResources.removeAll(keepingCapacity: false)
        sessionManager.clear()
        authenticatedRequestRateLimiter.reset()
        pendingPairings = []
        pendingConfirmations = []
        connectedAgentCount = 0
        connectedAgentNames = []
        transfer = nil
        pickedStore.clear()
        pickedAssetIdentifiers = []
        // Cleared when the session ends; while merely inactive the history view hides itself instead.
        recentActivities.removeAll(keepingCapacity: false)
        workspace.endSession()
    }

    private func ensureBridgeAvailable() throws {
        guard isApplicationActive else {
            throw BridgeAPIProblem(status: 503, code: "foreground_required", message: "Photo Courier must stay open in the foreground.")
        }
    }

    private func ensureHasPhotoSource() throws {
        guard photoAccessStatus.canRead || !pickedAssetIdentifiers.isEmpty else {
            throw BridgeAPIProblem(
                status: 403,
                code: "photo_permission_required",
                message: "No photos are available yet. Ask the user to pick photos in Photo Courier or enable photo library access."
            )
        }
    }

    private func ensureCanCreateJob() throws {
        try ensureBridgeAvailable()
        // Failed and cancelled jobs do not use up the session's allowance.
        let countedJobs = jobs.values.filter { $0.state != .failed && $0.state != .cancelled }.count
        guard countedJobs < LocalBridgeContract.maximumJobsPerSession else {
            throw BridgeAPIProblem(status: 429, code: "job_limit_reached", message: "Too many jobs in this session. Ask the user to reopen Photo Courier.")
        }
        guard !jobs.values.contains(where: { $0.state == .queued || $0.state == .running }) else {
            throw BridgeAPIProblem(status: 409, code: "courier_busy", message: "Photo Courier is busy with another job. Try again later.")
        }
    }

    private func runMetadataJob(identifier: UUID, request: PhotoExportRequest) async {
        updateJob(identifier) { $0.state = .running }
        do {
            let result = try await metadataExporter.export(request: request) { [weak self] completed, total in
                Task { @MainActor [weak self] in
                    self?.updateJob(identifier) {
                        $0.completedCount = completed
                        $0.totalCount = total
                    }
                }
            }
            updateJob(identifier) {
                $0.state = .succeeded
                $0.metadataResult = result
                $0.completedCount = result.exportedCount
                $0.totalCount = result.exportedCount
            }
            updateMetadataDeliveryStatus(identifier: identifier, phase: .awaitingDownload)
        } catch is CancellationError {
            failJob(identifier, state: .cancelled, code: "cancelled", message: "The request was cancelled.")
        } catch {
            let exportError = error as? PhotoExportError
            failJob(
                identifier,
                code: exportError?.code ?? "unexpected_error",
                message: error.localizedDescription
            )
        }
        jobTasks.removeValue(forKey: identifier)
    }

    private func runTextSearchJob(identifier: UUID, request: PhotoTextSearchRequest) async {
        updateJob(identifier) { $0.state = .running }
        do {
            let result = try await textSearcher.search(request: request) { [weak self] completed, total in
                Task { @MainActor [weak self] in
                    self?.updateJob(identifier) {
                        $0.completedCount = completed
                        $0.totalCount = total
                    }
                }
            }
            updateJob(identifier) {
                $0.state = .succeeded
                $0.metadataResult = result
                $0.scannedCount = result.scannedCount
                $0.truncated = result.truncated
                $0.completedCount = result.exportedCount
                $0.totalCount = result.exportedCount
            }
            updateMetadataDeliveryStatus(identifier: identifier, phase: .awaitingDownload)
        } catch is CancellationError {
            failJob(identifier, state: .cancelled, code: "cancelled", message: "The request was cancelled.")
        } catch {
            let exportError = error as? PhotoExportError
            failJob(
                identifier,
                code: exportError?.code ?? "unexpected_error",
                message: error.localizedDescription
            )
        }
        jobTasks.removeValue(forKey: identifier)
    }

    private func runImageJob(identifier: UUID, request: PhotoImageExportRequest) async {
        updateJob(identifier) { $0.state = .running }
        do {
            let result = try await imageExporter.export(request: request) { [weak self] completed, total in
                Task { @MainActor [weak self] in
                    self?.updateJob(identifier) {
                        $0.completedCount = completed
                        $0.totalCount = total
                    }
                }
            }
            updateJob(identifier) {
                $0.state = .succeeded
                $0.imageResult = result
                $0.completedCount = result.items.count
                $0.totalCount = result.items.count
            }
            updateImageDeliveryStatus(identifier: identifier)
        } catch is CancellationError {
            failJob(identifier, state: .cancelled, code: "cancelled", message: "The request was cancelled.")
        } catch {
            let exportError = error as? PhotoImageExportError
            failJob(
                identifier,
                code: exportError?.code ?? "unexpected_error",
                message: error.localizedDescription
            )
        }
        jobTasks.removeValue(forKey: identifier)
    }

    private func failJob(
        _ identifier: UUID,
        state: BridgeJobState = .failed,
        code: String,
        message: String
    ) {
        updateJob(identifier) {
            $0.state = state
            $0.errorCode = code
            $0.errorMessage = message
        }
        if transfer?.jobIdentifier == identifier {
            transfer = nil
        }
        updateActivity(id: identifier, summary: Self.activityFailureSummary(code: code), outcome: .failed)
    }

    /// API messages are written for agents; the read history shows a localized line chosen by the stable code.
    static func activityFailureSummary(code: String) -> String {
        switch code {
        case "no_photos":
            String(localized: "No photos in the requested dates")
        case "asset_not_found", "image_data_unavailable", "original_resource_unavailable", "icloud_download_timed_out":
            String(localized: "Some photos aren't available on this device")
        case "not_selected":
            String(localized: "Asked for photos you didn't pick")
        case "outside_session_window", "date_outside_session_window":
            String(localized: "Asked for photos outside the allowed date range")
        case "user_denied":
            String(localized: "Declined photo export")
        case "album_not_found":
            String(localized: "Album not found")
        case "insufficient_storage":
            String(localized: "Not enough storage on this device")
        case "cancelled":
            String(localized: "Request cancelled")
        default:
            String(localized: "Couldn't finish this request")
        }
    }

    private func updateJob(_ identifier: UUID, update: (inout Job) -> Void) {
        guard var job = jobs[identifier] else { return }
        update(&job)
        jobs[identifier] = job
        // While the job runs, the home screen mirrors its progress.
        if transfer?.jobIdentifier == identifier, job.state == .running {
            transfer?.completed = job.completedCount
            transfer?.total = job.totalCount
        }
    }

    private func ownedJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> Job {
        guard let job = jobs[identifier] else {
            throw BridgeAPIProblem(status: 404, code: "job_not_found", message: "No such job, or the session has ended.")
        }
        guard job.ownerIdentifier == client.identifier else {
            throw BridgeAPIProblem(status: 403, code: "job_not_owned", message: "This job belongs to another connection.")
        }
        return job
    }

    private func completedOwnedJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> Job {
        let job = try ownedJob(identifier: identifier, client: client)
        guard job.state == .succeeded else {
            throw BridgeAPIProblem(status: 409, code: "job_not_complete", message: "The job has not finished successfully.")
        }
        return job
    }

    private func status(for job: Job) -> BridgeJobStatusResponse {
        let base = "/v1/jobs/\(job.identifier.uuidString.lowercased())"
        let files: [BridgeJobFileResponse]? = job.imageResult.map { result in
            result.items.enumerated().map { offset, item in
                BridgeJobFileResponse(
                    sequence: offset + 1,
                    assetIdentifier: item.assetIdentifier,
                    filename: item.filename,
                    contentType: item.uniformTypeIdentifier
                        .flatMap(UTType.init)
                        .flatMap(\.preferredMIMEType)
                        ?? "application/octet-stream",
                    byteCount: item.byteCount,
                    sha256: item.sha256,
                    downloadURL: "\(base)/files/\(offset + 1)"
                )
            }
        }
        return BridgeJobStatusResponse(
            jobIdentifier: job.identifier,
            kind: job.kind,
            state: job.state,
            createdAt: job.createdAt,
            completedCount: job.completedCount,
            totalCount: job.totalCount,
            awaitingConfirmation: job.awaitingConfirmation ? true : nil,
            scannedCount: job.scannedCount,
            truncated: job.truncated,
            resultURL: job.metadataResult == nil ? nil : "\(base)/result",
            manifestURL: (job.metadataResult == nil && job.imageResult == nil) ? nil : "\(base)/manifest",
            files: files,
            failedItems: job.imageResult.flatMap { result in
                result.failures.isEmpty ? nil : result.failures.map {
                    BridgeJobFailedItemResponse(assetIdentifier: $0.assetIdentifier, code: $0.code, message: $0.message)
                }
            },
            errorCode: job.errorCode,
            errorMessage: job.errorMessage
        )
    }

    private func resource(
        url: URL,
        expectedByteCount: Int? = nil,
        contentType: String,
        onTransferComplete: (@Sendable (HTTPFileTransferOutcome) -> Void)? = nil
    ) throws -> BridgeDownloadResource {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BridgeAPIProblem(status: 410, code: "export_consumed", message: "This temporary file was already downloaded or removed. Create a new job.")
        }
        guard claimedResources.insert(url.standardizedFileURL).inserted else {
            throw BridgeAPIProblem(status: 410, code: "export_consumed", message: "This temporary file is already being downloaded. Create a new job.")
        }
        let byteCount: Int
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size <= UInt64(Int.max),
                  expectedByteCount == nil || UInt64(expectedByteCount!) == size else {
                claimedResources.remove(url.standardizedFileURL)
                throw BridgeAPIProblem(status: 500, code: "export_corrupt", message: "The exported file size does not match the manifest.")
            }
            byteCount = Int(size)
        } catch {
            claimedResources.remove(url.standardizedFileURL)
            throw error
        }
        let workspace = self.workspace
        return BridgeDownloadResource(
            fileURL: url,
            byteCount: byteCount,
            contentType: contentType,
            downloadFilename: url.lastPathComponent,
            onComplete: { outcome in
                // Single attempt either way: a cut-off download still deletes the copy.
                workspace.consume(url)
                onTransferComplete?(outcome)
            }
        )
    }

    private func requireScope(_ scope: BridgeAccessScope, client: BridgeAuthorizedClient) throws {
        guard client.scopes.contains(scope) else {
            throw BridgeAPIProblem(
                status: 403,
                code: "scope_not_granted",
                message: "This connection is not allowed to perform that photo operation."
            )
        }
    }

    private func generatedRequestIdentifier(prefix: String, identifier: UUID) -> String {
        "http-\(prefix)-\(identifier.uuidString.lowercased())"
    }

    /// Also called by the home screen when the oldest waiting request expires, so a card the
    /// agent gave up on disappears instead of failing when tapped.
    func refreshPendingPairings() {
        pendingPairings = sessionManager.pendingPairings
    }

    private func appendActivity(
        id: UUID = UUID(),
        clientName: String,
        summary: String,
        outcome: BridgeRecentActivity.Outcome
    ) {
        recentActivities.insert(
            BridgeRecentActivity(
                id: id,
                timestamp: Date(),
                clientName: clientName,
                summary: summary,
                outcome: outcome
            ),
            at: 0
        )
        if recentActivities.count > LocalBridgeContract.maximumRecentActivities {
            recentActivities.removeLast(recentActivities.count - LocalBridgeContract.maximumRecentActivities)
        }
    }

    private func updateActivity(
        id: UUID,
        summary: String,
        outcome: BridgeRecentActivity.Outcome,
        assetIdentifiers: [String] = []
    ) {
        guard let index = recentActivities.firstIndex(where: { $0.id == id }) else { return }
        recentActivities[index].timestamp = Date()
        recentActivities[index].summary = summary
        recentActivities[index].outcome = outcome
        recentActivities[index].assetIdentifiers = assetIdentifiers
    }
}
