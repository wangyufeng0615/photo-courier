@preconcurrency import Photos
import CryptoKit
import Foundation

enum PhotoAccessStatus: Equatable, Sendable {
    case notDetermined
    case limited
    case authorized
    case denied

    var displayName: String {
        switch self {
        case .notDetermined: "Not determined"
        case .limited: "Limited"
        case .authorized: "Authorized"
        case .denied: "Denied"
        }
    }

    var canRead: Bool {
        self == .limited || self == .authorized
    }
}

final class PhotoMetadataExporter: @unchecked Sendable {
    static let shared = PhotoMetadataExporter()
    /// Longest a single iCloud download may take before that photo is skipped.
    static let iCloudPhotoTimeout: TimeInterval = 90

    private let metadataReader: ImageMetadataReader
    private let fileEncoder: MetadataFileEncoder
    private let fileManager: FileManager
    private let workspace: any ExportWorkspaceProviding
    private let executionGate: PhotoExportExecutionGate
    private let pickedStore: PickedPhotoStore

    init(
        metadataReader: ImageMetadataReader = ImageMetadataReader(),
        fileEncoder: MetadataFileEncoder = MetadataFileEncoder(),
        fileManager: FileManager = .default,
        workspace: any ExportWorkspaceProviding = EphemeralExportManager.shared,
        executionGate: PhotoExportExecutionGate = .shared,
        pickedStore: PickedPhotoStore = .shared
    ) {
        self.metadataReader = metadataReader
        self.fileEncoder = fileEncoder
        self.fileManager = fileManager
        self.workspace = workspace
        self.executionGate = executionGate
        self.pickedStore = pickedStore
    }

    func accessStatus() -> PhotoAccessStatus {
        Self.mapAuthorizationStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    func requestAccess() async -> PhotoAccessStatus {
        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
        return Self.mapAuthorizationStatus(status)
    }

    func export(
        request: PhotoExportRequest,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PhotoExportResult {
        do {
            return try await executionGate.withExclusiveAccess { [self] in
                try await performExport(request: request, progress: progress)
            }
        } catch let error where isOutOfSpace(error) {
            throw PhotoExportError.insufficientStorage
        }
    }

    private func performExport(
        request: PhotoExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult {
        if let start = request.startDate, let end = request.endDateExclusive, end <= start {
            throw PhotoExportError.invalidDateRange
        }
        guard AgentContract.isValidRequestIdentifier(request.requestIdentifier) else {
            throw PhotoExportError.invalidRequestIdentifier
        }

        let destinations = try exportDestinations(for: request)
        let startedAt = Date()

        // Permissionless picked-photos path: serve directly from PickedPhotoStore without touching PHPhotoLibrary.
        if let restricted = request.restrictedToIdentifiers,
           !restricted.isEmpty,
           restricted.allSatisfy(PickedPhotoStore.isPickedIdentifier) {
            return try performPickedExport(
                identifiers: restricted,
                request: request,
                destinations: destinations,
                startedAt: startedAt,
                progress: progress
            )
        }

        guard accessStatus().canRead else { throw PhotoExportError.permissionRequired }
        let assets = try fetchAssets(for: request)
        guard !assets.isEmpty else { throw PhotoExportError.noPhotos }

        let stagingOutput = destinations.output
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinations.output.lastPathComponent).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: stagingOutput.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let outputHandle = try FileHandle(forWritingTo: stagingOutput)
        var outputHandleIsOpen = true
        defer {
            if outputHandleIsOpen { try? outputHandle.close() }
            try? fileManager.removeItem(at: stagingOutput)
        }

        var outputHasher = SHA256()
        var outputByteCount = 0
        let header = try fileEncoder.headerData(for: request.format)
        if !header.isEmpty {
            try outputHandle.write(contentsOf: header)
            outputHasher.update(data: header)
            outputByteCount += header.count
        }

        var exportedCount = 0
        var skippedExtendedMetadataCount = 0
        var gpsCount = 0

        for index in 0..<assets.count {
            try Task.checkCancellation()
            let asset = assets[index]
            let resource = preferredPhotoResource(for: asset)
            let location = request.includeLocation ? asset.location : nil
            var record = PhotoMetadataRecord(
                assetIdentifier: asset.localIdentifier,
                filename: resource?.originalFilename,
                uniformTypeIdentifier: resource?.uniformTypeIdentifier,
                creationDate: asset.creationDate,
                modificationDate: asset.modificationDate,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                isFavorite: asset.isFavorite,
                isHidden: asset.isHidden,
                mediaSubtypes: asset.mediaSubtypes.rawValue,
                sourceType: asset.sourceType.rawValue,
                latitude: location?.coordinate.latitude,
                longitude: location?.coordinate.longitude,
                altitude: location?.altitude,
                horizontalAccuracy: location?.horizontalAccuracy
            )

            if record.latitude != nil, record.longitude != nil {
                gpsCount += 1
            }

            if request.includeExtendedMetadata {
                var extended: ExtendedImageMetadata?
                do {
                    extended = try await metadataReader.read(
                        asset: asset,
                        allowNetworkAccess: false,
                        includeLocation: request.includeLocation
                    )
                    record.onDevice = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    record.onDevice = false
                }
                if extended == nil, request.allowsICloudDownload {
                    extended = try? await withPhotoTimeout(seconds: Self.iCloudPhotoTimeout) { [metadataReader] in
                        try await metadataReader.read(
                            asset: asset,
                            allowNetworkAccess: true,
                            includeLocation: request.includeLocation
                        )
                    }
                    try Task.checkCancellation()
                }
                if let extended {
                    record.uniformTypeIdentifier = extended.uniformTypeIdentifier ?? record.uniformTypeIdentifier
                    record.cameraMake = extended.cameraMake
                    record.cameraModel = extended.cameraModel
                    record.lensModel = extended.lensModel
                    record.software = extended.software
                    record.dateTimeOriginal = extended.dateTimeOriginal
                    record.exposureTimeSeconds = extended.exposureTimeSeconds
                    record.fNumber = extended.fNumber
                    record.isoSpeed = extended.isoSpeed
                    record.focalLengthMM = extended.focalLengthMM
                    record.focalLength35MM = extended.focalLength35MM
                    record.exposureBiasEV = extended.exposureBiasEV
                    record.orientation = extended.orientation
                    record.rawMetadata = extended.rawMetadata
                } else {
                    skippedExtendedMetadataCount += 1
                }
            }

            let encodedRecord = try fileEncoder.recordData(record, format: request.format)
            try outputHandle.write(contentsOf: encodedRecord)
            outputHasher.update(data: encodedRecord)
            outputByteCount += encodedRecord.count
            exportedCount += 1
            progress?(index + 1, assets.count)
        }

        try outputHandle.synchronize()
        try outputHandle.close()
        outputHandleIsOpen = false
        try fileManager.moveItem(at: stagingOutput, to: destinations.output)
        let sha256 = outputHasher.finalize().map { String(format: "%02x", $0) }.joined()

        let manifest = PhotoExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: startedAt,
            completedAt: Date(),
            request: .init(request),
            output: .init(
                filename: destinations.output.lastPathComponent,
                byteCount: outputByteCount,
                sha256: sha256,
                exportedCount: exportedCount,
                gpsCount: gpsCount,
                skippedExtendedMetadataCount: skippedExtendedMetadataCount
            )
        )
        try encodeManifest(manifest).write(to: destinations.manifest, options: .atomic)

        return PhotoExportResult(
            requestIdentifier: request.requestIdentifier,
            fileURL: destinations.output,
            manifestURL: destinations.manifest,
            exportedCount: exportedCount,
            gpsCount: gpsCount,
            skippedExtendedMetadataCount: skippedExtendedMetadataCount,
            byteCount: outputByteCount,
            sha256: sha256
        )
    }

    private func performPickedExport(
        identifiers: [String],
        request: PhotoExportRequest,
        destinations: (output: URL, manifest: URL),
        startedAt: Date,
        progress: (@Sendable (Int, Int) -> Void)?
    ) throws -> PhotoExportResult {
        var records: [PhotoMetadataRecord] = []
        for id in identifiers {
            try Task.checkCancellation()
            guard let record = try? pickedStore.metadataRecord(
                for: id,
                includeLocation: request.includeLocation,
                includeExtendedMetadata: request.includeExtendedMetadata
            ) else { continue }
            if let start = request.startDate, let end = request.endDateExclusive, let created = record.creationDate {
                guard created >= start, created < end else { continue }
            }
            records.append(record)
        }
        guard !records.isEmpty else { throw PhotoExportError.noPhotos }

        let stagingOutput = destinations.output
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinations.output.lastPathComponent).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: stagingOutput.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let outputHandle = try FileHandle(forWritingTo: stagingOutput)
        var outputHandleIsOpen = true
        defer {
            if outputHandleIsOpen { try? outputHandle.close() }
            try? fileManager.removeItem(at: stagingOutput)
        }

        var outputHasher = SHA256()
        var outputByteCount = 0
        var gpsCount = 0
        let header = try fileEncoder.headerData(for: request.format)
        if !header.isEmpty {
            try outputHandle.write(contentsOf: header)
            outputHasher.update(data: header)
            outputByteCount += header.count
        }
        for (index, record) in records.enumerated() {
            if record.latitude != nil, record.longitude != nil { gpsCount += 1 }
            let encoded = try fileEncoder.recordData(record, format: request.format)
            try outputHandle.write(contentsOf: encoded)
            outputHasher.update(data: encoded)
            outputByteCount += encoded.count
            progress?(index + 1, records.count)
        }
        try outputHandle.synchronize()
        try outputHandle.close()
        outputHandleIsOpen = false
        try fileManager.moveItem(at: stagingOutput, to: destinations.output)
        let sha256 = outputHasher.finalize().map { String(format: "%02x", $0) }.joined()

        let manifest = PhotoExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: startedAt,
            completedAt: Date(),
            request: .init(request),
            output: .init(
                filename: destinations.output.lastPathComponent,
                byteCount: outputByteCount,
                sha256: sha256,
                exportedCount: records.count,
                gpsCount: gpsCount,
                skippedExtendedMetadataCount: 0
            )
        )
        try encodeManifest(manifest).write(to: destinations.manifest, options: .atomic)
        return PhotoExportResult(
            requestIdentifier: request.requestIdentifier,
            fileURL: destinations.output,
            manifestURL: destinations.manifest,
            exportedCount: records.count,
            gpsCount: gpsCount,
            skippedExtendedMetadataCount: 0,
            byteCount: outputByteCount,
            sha256: sha256
        )
    }

    /// Images matching the request, oldest first. Dates, favorites and the album are filtered
    /// by Photos; screenshots, session window, and the user's own pick are filtered here.
    private func fetchAssets(for request: PhotoExportRequest) throws -> [PHAsset] {
        var predicates: [NSPredicate] = []
        let effectiveStart: Date? = {
            switch (request.startDate, request.earliestAllowedDate) {
            case (let start?, let earliest?): max(start, earliest)
            case (let start?, nil): start
            case (nil, let earliest?): earliest
            case (nil, nil): nil
            }
        }()
        if let start = effectiveStart, let end = request.endDateExclusive {
            guard end > start else { return [] }
            predicates.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate))
        } else if let start = effectiveStart {
            predicates.append(NSPredicate(format: "creationDate >= %@", start as NSDate))
        } else if let end = request.endDateExclusive {
            predicates.append(NSPredicate(format: "creationDate < %@", end as NSDate))
        }
        if request.favoritesOnly {
            predicates.append(NSPredicate(format: "favorite == YES"))
        }

        var assets: [PHAsset]
        if let picked = request.restrictedToIdentifiers {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: picked, options: nil)
            assets = result.objects(at: IndexSet(integersIn: 0..<result.count))
            assets = assets.filter { asset in
                guard asset.mediaType == .image, !asset.isHidden else { return false }
                if request.favoritesOnly, !asset.isFavorite { return false }
                if let start = request.startDate, let end = request.endDateExclusive {
                    guard let created = asset.creationDate, created >= start, created < end else { return false }
                }
                return true
            }
            if let albumIdentifier = request.albumIdentifier {
                let inAlbum = Set(try albumAssets(albumIdentifier, predicates: []).map(\.localIdentifier))
                assets = assets.filter { inAlbum.contains($0.localIdentifier) }
            }
        } else if let albumIdentifier = request.albumIdentifier {
            assets = try albumAssets(albumIdentifier, predicates: predicates)
        } else {
            let options = PHFetchOptions()
            options.predicate = predicates.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            options.includeHiddenAssets = false
            let result = PHAsset.fetchAssets(with: .image, options: options)
            assets = result.objects(at: IndexSet(integersIn: 0..<result.count))
        }

        if request.screenshotsOnly {
            assets = assets.filter { $0.mediaSubtypes.contains(.photoScreenshot) }
        } else if request.excludeScreenshots {
            assets = assets.filter { !$0.mediaSubtypes.contains(.photoScreenshot) }
        }
        return assets.sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
    }

    private func albumAssets(_ identifier: String, predicates: [NSPredicate]) throws -> [PHAsset] {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            throw PhotoExportError.albumNotFound
        }
        let options = PHFetchOptions()
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates:
            [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)] + predicates)
        options.includeHiddenAssets = false
        let result = PHAsset.fetchAssets(in: album, options: options)
        return result.objects(at: IndexSet(integersIn: 0..<result.count))
    }

    /// The user's own albums with how many accessible photos each holds (respecting any session
    /// date window); empty albums are left out.
    func albums(earliestAllowedDate: Date? = nil) async -> [BridgeAlbumResponse] {
        guard accessStatus().canRead else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            var albums: [BridgeAlbumResponse] = []
            collections.enumerateObjects { collection, _, _ in
                let options = PHFetchOptions()
                var predicates = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
                if let earliestAllowedDate {
                    predicates.append(NSPredicate(format: "creationDate >= %@", earliestAllowedDate as NSDate))
                }
                options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
                options.includeHiddenAssets = false
                let count = PHAsset.fetchAssets(in: collection, options: options).count
                guard count > 0 else { return }
                albums.append(BridgeAlbumResponse(
                    albumIdentifier: collection.localIdentifier,
                    title: collection.localizedTitle ?? "",
                    photoCount: count
                ))
            }
            return albums.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }.value
    }

    private func preferredPhotoResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo })
            ?? resources.first
    }

    private func exportDestinations(for request: PhotoExportRequest) throws -> (output: URL, manifest: URL) {
        let exports = try workspace.currentSessionDirectory()

        let basename = "photo-metadata-\(request.requestIdentifier)"
        return (
            exports.appendingPathComponent("\(basename).\(request.format.fileExtension)"),
            exports.appendingPathComponent("\(basename).manifest.json")
        )
    }

    private func encodeManifest(_ manifest: PhotoExportManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(manifest)
    }

    private func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && error.code == CocoaError.fileWriteOutOfSpace.rawValue
    }

    static func mapAuthorizationStatus(_ status: PHAuthorizationStatus) -> PhotoAccessStatus {
        switch status {
        case .authorized: .authorized
        case .limited: .limited
        case .notDetermined: .notDetermined
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }
}
