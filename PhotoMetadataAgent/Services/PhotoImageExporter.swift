@preconcurrency import Photos
import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

final class PhotoImageExporter: @unchecked Sendable {
    static let shared = PhotoImageExporter()

    private let imageManager: PHImageManager
    private let resourceManager: PHAssetResourceManager
    private let fileManager: FileManager
    private let workspace: any ExportWorkspaceProviding
    private let executionGate: PhotoExportExecutionGate
    private let pickedStore: PickedPhotoStore

    init(
        imageManager: PHImageManager = .default(),
        resourceManager: PHAssetResourceManager = .default(),
        fileManager: FileManager = .default,
        workspace: any ExportWorkspaceProviding = EphemeralExportManager.shared,
        executionGate: PhotoExportExecutionGate = .shared,
        pickedStore: PickedPhotoStore = .shared
    ) {
        self.imageManager = imageManager
        self.resourceManager = resourceManager
        self.fileManager = fileManager
        self.workspace = workspace
        self.executionGate = executionGate
        self.pickedStore = pickedStore
    }

    func export(
        request: PhotoImageExportRequest,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PhotoImageExportResult {
        do {
            return try await executionGate.withExclusiveAccess { [self] in
                try await performExport(request: request, progress: progress)
            }
        } catch let error where isOutOfSpace(error) {
            throw PhotoImageExportError.insufficientStorage
        }
    }

    private func performExport(
        request: PhotoImageExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoImageExportResult {
        try PhotoImageExportValidator.validate(
            request,
            originalExportAllowed: true
        )
        let hasPickedOnly = request.assetIdentifiers.allSatisfy(PickedPhotoStore.isPickedIdentifier)
        if !hasPickedOnly {
            guard canReadPhotos else { throw PhotoImageExportError.permissionRequired }
        }

        let finalDirectory = try exportDirectory(for: request.requestIdentifier)

        let libraryIDs = request.assetIdentifiers.filter { !PickedPhotoStore.isPickedIdentifier($0) }
        let assetsByIdentifier = libraryIDs.isEmpty ? [:] : fetchAssets(identifiers: libraryIDs)
        let startedAt = Date()
        let stagingDirectory = finalDirectory
            .deletingLastPathComponent()
            .appendingPathComponent(".\(finalDirectory.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: true)
        let imagesDirectory = stagingDirectory.appendingPathComponent("images", isDirectory: true)
        try fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingDirectory) }

        var items: [PhotoImageExportItem] = []
        items.reserveCapacity(request.assetIdentifiers.count)
        var failures: [PhotoImageExportFailure] = []
        var firstFailure: PhotoImageExportError?

        for (index, identifier) in request.assetIdentifiers.enumerated() {
            try Task.checkCancellation()
            do {
                if let allowed = request.allowedIdentifiers, !allowed.contains(identifier) {
                    throw PhotoImageExportError.notSelected(identifier)
                }
                if PickedPhotoStore.isPickedIdentifier(identifier) {
                    let item = try exportPickedPhoto(
                        identifier: identifier,
                        index: index,
                        representation: request.representation,
                        maximumEdgePixels: request.maximumEdgePixels ?? ImageExportContract.defaultMaximumEdgePixels,
                        directory: imagesDirectory
                    )
                    items.append(item)
                    progress?(index + 1, request.assetIdentifiers.count)
                    continue
                }
                guard let asset = assetsByIdentifier[identifier] else {
                    throw PhotoImageExportError.assetNotFound(identifier)
                }
                if let earliest = request.earliestAllowedDate,
                   let created = asset.creationDate,
                   created < earliest {
                    throw PhotoImageExportError.outsideSessionWindow(identifier)
                }
                let allowNetwork = request.allowsICloudDownload
                let export: @Sendable () async throws -> PhotoImageExportItem = { [self] in
                    switch request.representation {
                    case .preview:
                        try await exportPreview(
                            asset: asset,
                            index: index,
                            maximumEdgePixels: request.maximumEdgePixels ?? ImageExportContract.defaultMaximumEdgePixels,
                            allowNetworkAccess: allowNetwork,
                            directory: imagesDirectory
                        )
                    case .original:
                        try await exportOriginal(
                            asset: asset,
                            index: index,
                            allowNetworkAccess: allowNetwork,
                            directory: imagesDirectory
                        )
                    }
                }
                let item: PhotoImageExportItem
                if allowNetwork {
                    // A stalled iCloud download must not hold the one-job-at-a-time queue forever.
                    do {
                        item = try await withPhotoTimeout(seconds: PhotoMetadataExporter.iCloudPhotoTimeout, export)
                    } catch is PhotoTimeoutError {
                        throw PhotoImageExportError.iCloudDownloadTimedOut(identifier)
                    }
                } else {
                    item = try await export()
                }
                items.append(item)
            } catch let error as PhotoImageExportError where error.failedAssetIdentifier != nil {
                // One unreadable photo (outside the allowed library, or only in iCloud) is
                // reported and skipped; the job fails only when no photo could be exported.
                firstFailure = firstFailure ?? error
                failures.append(PhotoImageExportFailure(
                    assetIdentifier: identifier,
                    code: error.code,
                    message: error.localizedDescription
                ))
            }
            progress?(index + 1, request.assetIdentifiers.count)
        }
        if items.isEmpty, let firstFailure {
            throw firstFailure
        }

        let manifest = PhotoImageExportManifest(
            requestIdentifier: request.requestIdentifier,
            startedAt: startedAt,
            completedAt: Date(),
            request: .init(request),
            directoryName: finalDirectory.lastPathComponent,
            items: items,
            failedItems: failures
        )
        let manifestURL = stagingDirectory.appendingPathComponent("manifest.json")
        try encodeManifest(manifest).write(to: manifestURL, options: .atomic)
        try fileManager.moveItem(at: stagingDirectory, to: finalDirectory)

        return PhotoImageExportResult(
            requestIdentifier: request.requestIdentifier,
            directoryURL: finalDirectory,
            manifestURL: finalDirectory.appendingPathComponent("manifest.json"),
            items: items,
            failures: failures
        )
    }

    private var canReadPhotos: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    /// Readable images by ID; hidden photos, videos and IDs outside the allowed library are left out.
    private func fetchAssets(identifiers: [String]) -> [String: PHAsset] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var byIdentifier: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image, !asset.isHidden else { return }
            byIdentifier[asset.localIdentifier] = asset
        }
        return byIdentifier
    }

    private func exportPickedPhoto(
        identifier: String,
        index: Int,
        representation: PhotoImageRepresentation,
        maximumEdgePixels: Int,
        directory: URL
    ) throws -> PhotoImageExportItem {
        guard let picked = pickedStore.item(for: identifier) else {
            throw PhotoImageExportError.assetNotFound(identifier)
        }
        switch representation {
        case .preview:
            guard let image = pickedStore.previewUIImage(for: identifier, maximumEdgePixels: maximumEdgePixels),
                  let outputData = image.jpegData(compressionQuality: ImageExportContract.previewJPEGQuality),
                  let cgImage = image.cgImage
            else {
                throw PhotoImageExportError.imageDataUnavailable(identifier)
            }
            let filename = String(format: "%04d.jpg", index + 1)
            let url = directory.appendingPathComponent(filename)
            try outputData.write(to: url, options: .atomic)
            return PhotoImageExportItem(
                assetIdentifier: identifier,
                filename: "images/\(filename)",
                originalFilename: picked.filename,
                uniformTypeIdentifier: UTType.jpeg.identifier,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height,
                byteCount: outputData.count,
                sha256: sha256Hex(outputData)
            )
        case .original:
            let ext = picked.fileURL.pathExtension.isEmpty ? "bin" : picked.fileURL.pathExtension
            let filename = String(format: "%04d.%@", index + 1, ext)
            let url = directory.appendingPathComponent(filename)
            try fileManager.copyItem(at: picked.fileURL, to: url)
            let byteCount = try fileByteCount(at: url)
            return PhotoImageExportItem(
                assetIdentifier: identifier,
                filename: "images/\(filename)",
                originalFilename: picked.filename,
                uniformTypeIdentifier: picked.uniformTypeIdentifier,
                pixelWidth: picked.pixelWidth,
                pixelHeight: picked.pixelHeight,
                byteCount: byteCount,
                sha256: try sha256Hex(fileAt: url)
            )
        }
    }

    private func exportPreview(
        asset: PHAsset,
        index: Int,
        maximumEdgePixels: Int,
        allowNetworkAccess: Bool,
        directory: URL
    ) async throws -> PhotoImageExportItem {
        let image: UIImage
        do {
            image = try await previewImage(
                asset: asset,
                maximumEdgePixels: maximumEdgePixels,
                allowNetworkAccess: allowNetworkAccess
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PhotoImageExportError.imageDataUnavailable(asset.localIdentifier)
        }
        guard let outputData = image.jpegData(
            compressionQuality: ImageExportContract.previewJPEGQuality
        ), let cgImage = image.cgImage
        else {
            throw PhotoImageExportError.imageDataUnavailable(asset.localIdentifier)
        }
        let filename = String(format: "%04d.jpg", index + 1)
        let url = directory.appendingPathComponent(filename)
        try outputData.write(to: url, options: .atomic)
        let resource = preferredPhotoResource(for: asset)
        return PhotoImageExportItem(
            assetIdentifier: asset.localIdentifier,
            filename: "images/\(filename)",
            originalFilename: resource?.originalFilename,
            uniformTypeIdentifier: UTType.jpeg.identifier,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            byteCount: outputData.count,
            sha256: sha256Hex(outputData)
        )
    }

    private func exportOriginal(
        asset: PHAsset,
        index: Int,
        allowNetworkAccess: Bool,
        directory: URL
    ) async throws -> PhotoImageExportItem {
        guard let resource = preferredPhotoResource(for: asset) else {
            throw PhotoImageExportError.originalResourceUnavailable(asset.localIdentifier)
        }
        let filename = String(format: "%04d.%@", index + 1, fileExtension(for: resource))
        let url = directory.appendingPathComponent(filename)
        do {
            try await write(resource: resource, to: url, allowNetworkAccess: allowNetworkAccess)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error where isOutOfSpace(error) {
            throw PhotoImageExportError.insufficientStorage
        } catch {
            throw PhotoImageExportError.originalResourceUnavailable(asset.localIdentifier)
        }
        let byteCount = try fileByteCount(at: url)
        return PhotoImageExportItem(
            assetIdentifier: asset.localIdentifier,
            filename: "images/\(filename)",
            originalFilename: resource.originalFilename,
            uniformTypeIdentifier: resource.uniformTypeIdentifier,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            byteCount: byteCount,
            sha256: try sha256Hex(fileAt: url)
        )
    }

    private func previewImage(
        asset: PHAsset,
        maximumEdgePixels: Int,
        allowNetworkAccess: Bool
    ) async throws -> UIImage {
        let state = PhotoRequestState<UIImage>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = allowNetworkAccess
                options.version = .current
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .exact
                let targetSize = CGSize(width: maximumEdgePixels, height: maximumEdgePixels)
                let requestIdentifier = imageManager.requestImage(
                    for: asset,
                    targetSize: targetSize,
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        state.resolve(.failure(CancellationError()))
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        state.resolve(.failure(error))
                    } else if let image {
                        state.resolve(.success(image))
                    } else {
                        state.resolve(.failure(
                            PhotoImageExportError.imageDataUnavailable(asset.localIdentifier)
                        ))
                    }
                }
                state.setCancellationAction { [imageManager] in
                    imageManager.cancelImageRequest(requestIdentifier)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private func write(
        resource: PHAssetResource,
        to url: URL,
        allowNetworkAccess: Bool
    ) async throws {
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try LockedFileWriter(url: url)
        let state = PhotoRequestState<Void>()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = allowNetworkAccess
                let requestIdentifier = resourceManager.requestData(
                    for: resource,
                    options: options
                ) { data in
                    writer.write(data)
                } completionHandler: { error in
                    let writerError = writer.close()
                    if let error {
                        state.resolve(.failure(error))
                    } else if let writerError {
                        state.resolve(.failure(writerError))
                    } else {
                        state.resolve(.success(()))
                    }
                }
                state.setCancellationAction { [resourceManager] in
                    resourceManager.cancelDataRequest(requestIdentifier)
                    _ = writer.close()
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    /// An edited photo has a `.fullSizePhoto` render; sending it keeps the user's crops,
    /// markup, and removed location instead of bypassing them with the unedited `.photo`.
    private func preferredPhotoResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo })
    }

    private func fileExtension(for resource: PHAssetResource) -> String {
        let originalExtension = URL(fileURLWithPath: resource.originalFilename).pathExtension.lowercased()
        if !originalExtension.isEmpty,
           originalExtension.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            return originalExtension
        }
        return UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "bin"
    }

    private func exportDirectory(for requestIdentifier: String) throws -> URL {
        let exports = try workspace.currentSessionDirectory()
        return exports.appendingPathComponent("photo-images-\(requestIdentifier)", isDirectory: true)
    }

    private func encodeManifest(_ manifest: PhotoImageExportManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(manifest)
    }

    private func fileByteCount(at url: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size <= UInt64(Int.max) else { throw CocoaError(.fileReadTooLarge) }
        return Int(size)
    }

    private func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && error.code == CocoaError.fileWriteOutOfSpace.rawValue
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct PhotoTimeoutError: Error {}

/// Runs `operation` and cancels it after `seconds`, throwing `PhotoTimeoutError`. Cancelling
/// reaches the Photos request through `PhotoRequestState`, so the download stops too.
func withPhotoTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw PhotoTimeoutError()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw PhotoTimeoutError() }
        return first
    }
}

/// Bridges one Photos request to async/await with cancellation; shared with the metadata reader.
final class PhotoRequestState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var cancellationAction: (@Sendable () -> Void)?
    private var isTerminal = false
    private var wasCancelled = false

    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        guard !isTerminal else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setCancellationAction(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !isTerminal else {
            let shouldRun = wasCancelled
            lock.unlock()
            if shouldRun { action() }
            return
        }
        cancellationAction = action
        lock.unlock()
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !isTerminal else {
            lock.unlock()
            return
        }
        isTerminal = true
        let continuation = continuation
        self.continuation = nil
        cancellationAction = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func cancel() {
        lock.lock()
        guard !isTerminal else {
            lock.unlock()
            return
        }
        isTerminal = true
        wasCancelled = true
        let continuation = continuation
        self.continuation = nil
        let cancellationAction = cancellationAction
        self.cancellationAction = nil
        lock.unlock()

        cancellationAction?()
        continuation?.resume(throwing: CancellationError())
    }
}

private final class LockedFileWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var isClosed = false
    private var writeError: Error?

    init(url: URL) throws {
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, writeError == nil else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            writeError = error
        }
    }

    @discardableResult
    func close() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return writeError }
        isClosed = true
        do {
            try handle.close()
        } catch where writeError == nil {
            writeError = error
        } catch {}
        return writeError
    }
}
