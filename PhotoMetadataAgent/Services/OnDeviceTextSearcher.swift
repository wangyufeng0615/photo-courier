@preconcurrency import Photos
import CryptoKit
import Foundation
import UIKit
import Vision

/// 100% offline on-device Vision OCR pre-filter. Unmatched photos never leave the device;
/// only matched photos and short matched text snippets are written to the single-use JSONL output.
final class OnDeviceTextSearcher: @unchecked Sendable {
    static let shared = OnDeviceTextSearcher()

    private let imageManager: PHImageManager
    private let fileEncoder: MetadataFileEncoder
    private let fileManager: FileManager
    private let workspace: any ExportWorkspaceProviding
    private let executionGate: PhotoExportExecutionGate
    private let pickedStore: PickedPhotoStore

    init(
        imageManager: PHImageManager = .default(),
        fileEncoder: MetadataFileEncoder = MetadataFileEncoder(),
        fileManager: FileManager = .default,
        workspace: any ExportWorkspaceProviding = EphemeralExportManager.shared,
        executionGate: PhotoExportExecutionGate = .shared,
        pickedStore: PickedPhotoStore = .shared
    ) {
        self.imageManager = imageManager
        self.fileEncoder = fileEncoder
        self.fileManager = fileManager
        self.workspace = workspace
        self.executionGate = executionGate
        self.pickedStore = pickedStore
    }

    func search(
        request: PhotoTextSearchRequest,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PhotoExportResult {
        do {
            return try await executionGate.withExclusiveAccess { [self] in
                try await performSearch(request: request, progress: progress)
            }
        } catch let error where isOutOfSpace(error) {
            throw PhotoExportError.insufficientStorage
        }
    }

    private func performSearch(
        request: PhotoTextSearchRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult {
        guard AgentContract.isValidRequestIdentifier(request.requestIdentifier) else {
            throw PhotoExportError.invalidRequestIdentifier
        }
        let exports = try workspace.currentSessionDirectory()
        let basename = "photo-text-search-\(request.requestIdentifier)"
        let outputURL = exports.appendingPathComponent("\(basename).jsonl")
        let manifestURL = exports.appendingPathComponent("\(basename).manifest.json")
        let startedAt = Date()

        // Permissionless picked-photo search path.
        if let restricted = request.restrictedToIdentifiers,
           !restricted.isEmpty,
           restricted.allSatisfy(PickedPhotoStore.isPickedIdentifier) {
            let candidates = Array(restricted.prefix(request.maximumCandidates))
            let truncated = restricted.count > candidates.count
            var matched: [PhotoMetadataRecord] = []
            for (index, identifier) in candidates.enumerated() {
                try Task.checkCancellation()
                if let image = pickedStore.previewUIImage(for: identifier, maximumEdgePixels: 1_600),
                   let cgImage = image.cgImage,
                   let snippets = try recognizeMatches(in: cgImage, queries: request.queries, matchMode: request.matchMode) {
                    if var record = try? pickedStore.metadataRecord(
                        for: identifier,
                        includeLocation: request.includeLocation,
                        includeExtendedMetadata: false
                    ) {
                        if let start = request.startDate, let end = request.endDateExclusive, let created = record.creationDate {
                            guard created >= start, created < end else {
                                progress?(index + 1, candidates.count)
                                continue
                            }
                        }
                        if request.includeSnippets {
                            record.matchedTextSnippets = snippets
                        }
                        matched.append(record)
                    }
                }
                progress?(index + 1, candidates.count)
            }
            return try writeResults(
                records: matched,
                scannedCount: candidates.count,
                truncated: truncated,
                request: request,
                outputURL: outputURL,
                manifestURL: manifestURL,
                startedAt: startedAt
            )
        }

        let status = PhotoMetadataExporter.mapAuthorizationStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        guard status.canRead else { throw PhotoExportError.permissionRequired }

        let allAssets = try fetchCandidatesNewestFirst(for: request)
        guard !allAssets.isEmpty else { throw PhotoExportError.noPhotos }
        let candidates = Array(allAssets.prefix(request.maximumCandidates))
        let truncated = allAssets.count > candidates.count

        var matched: [PhotoMetadataRecord] = []
        for (index, asset) in candidates.enumerated() {
            try Task.checkCancellation()
            let image: UIImage?
            do {
                if request.allowsICloudDownload {
                    image = try await withPhotoTimeout(seconds: PhotoMetadataExporter.iCloudPhotoTimeout) { [self] in
                        try await loadOCRImage(asset: asset, allowNetworkAccess: true)
                    }
                } else {
                    image = try await loadOCRImage(asset: asset, allowNetworkAccess: false)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                image = nil
            }
            if let cgImage = image?.cgImage,
               let snippets = try recognizeMatches(in: cgImage, queries: request.queries, matchMode: request.matchMode) {
                let resource = preferredPhotoResource(for: asset)
                let location = request.includeLocation ? asset.location : nil
                let record = PhotoMetadataRecord(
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
                    horizontalAccuracy: location?.horizontalAccuracy,
                    matchedTextSnippets: request.includeSnippets ? snippets : nil
                )
                matched.append(record)
            }
            progress?(index + 1, candidates.count)
        }

        return try writeResults(
            records: matched,
            scannedCount: candidates.count,
            truncated: truncated,
            request: request,
            outputURL: outputURL,
            manifestURL: manifestURL,
            startedAt: startedAt
        )
    }

    private func recognizeMatches(
        in cgImage: CGImage,
        queries: [String],
        matchMode: TextSearchMatchMode
    ) throws -> [String]? {
        try autoreleasepool {
            let visionRequest = VNRecognizeTextRequest()
            visionRequest.recognitionLevel = .accurate
            visionRequest.usesLanguageCorrection = true
            visionRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            visionRequest.automaticallyDetectsLanguage = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([visionRequest])
            let lines = (visionRequest.results ?? []).compactMap { observation -> String? in
                let text = observation.topCandidates(1).first?.string
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (text?.isEmpty == false) ? text : nil
            }
            guard !lines.isEmpty else { return nil }
            let joined = lines.joined(separator: "\n")
            let isMatch: Bool
            switch matchMode {
            case .any:
                isMatch = queries.contains { joined.localizedCaseInsensitiveContains($0) }
            case .all:
                isMatch = queries.allSatisfy { joined.localizedCaseInsensitiveContains($0) }
            }
            guard isMatch else { return nil }

            var snippets: [String] = []
            for line in lines where queries.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                let clipped = line.count > LocalBridgeContract.textSearchSnippetLength
                    ? String(line.prefix(LocalBridgeContract.textSearchSnippetLength)) + "…"
                    : line
                if !snippets.contains(clipped) {
                    snippets.append(clipped)
                }
                if snippets.count == 3 { break }
            }
            return snippets
        }
    }

    private func writeResults(
        records: [PhotoMetadataRecord],
        scannedCount: Int,
        truncated: Bool,
        request: PhotoTextSearchRequest,
        outputURL: URL,
        manifestURL: URL,
        startedAt: Date
    ) throws -> PhotoExportResult {
        let stagingOutput = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent).\(UUID().uuidString).tmp")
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
        for record in records {
            if record.latitude != nil, record.longitude != nil { gpsCount += 1 }
            let encoded = try fileEncoder.recordData(record, format: .jsonl)
            try outputHandle.write(contentsOf: encoded)
            outputHasher.update(data: encoded)
            outputByteCount += encoded.count
        }
        try outputHandle.synchronize()
        try outputHandle.close()
        outputHandleIsOpen = false
        try fileManager.moveItem(at: stagingOutput, to: outputURL)
        let sha256 = outputHasher.finalize().map { String(format: "%02x", $0) }.joined()

        let manifest = PhotoExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: startedAt,
            completedAt: Date(),
            request: .init(request),
            output: .init(
                filename: outputURL.lastPathComponent,
                byteCount: outputByteCount,
                sha256: sha256,
                exportedCount: records.count,
                gpsCount: gpsCount,
                skippedExtendedMetadataCount: 0,
                scannedCount: scannedCount,
                truncated: truncated
            )
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)

        return PhotoExportResult(
            requestIdentifier: request.requestIdentifier,
            fileURL: outputURL,
            manifestURL: manifestURL,
            exportedCount: records.count,
            gpsCount: gpsCount,
            skippedExtendedMetadataCount: 0,
            byteCount: outputByteCount,
            sha256: sha256,
            scannedCount: scannedCount,
            truncated: truncated
        )
    }

    private func fetchCandidatesNewestFirst(for request: PhotoTextSearchRequest) throws -> [PHAsset] {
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
        return assets.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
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

    private func loadOCRImage(asset: PHAsset, allowNetworkAccess: Bool) async throws -> UIImage {
        let state = PhotoRequestState<UIImage>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = allowNetworkAccess
                options.isSynchronous = false
                options.version = .current

                let targetSize = CGSize(width: 1_600, height: 1_600)
                let requestID = imageManager.requestImage(
                    for: asset,
                    targetSize: targetSize,
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        state.resolve(.failure(CancellationError()))
                        return
                    }
                    if let isDegraded = info?[PHImageResultIsDegradedKey] as? Bool, isDegraded {
                        return
                    }
                    if let image {
                        state.resolve(.success(image))
                    } else {
                        state.resolve(.failure(PhotoExportError.imageDataUnavailable))
                    }
                }
                state.setCancellationAction { [imageManager] in
                    imageManager.cancelImageRequest(requestID)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private func preferredPhotoResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo })
            ?? resources.first
    }

    private func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && error.code == CocoaError.fileWriteOutOfSpace.rawValue
    }
}
