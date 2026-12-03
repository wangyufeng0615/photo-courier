import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Holds photos picked directly via iOS's out-of-process PhotosPicker when the user has not
/// granted Photo Library access. Files live in a protected temporary directory excluded from
/// backups and are wiped completely when cleared or when Photo Courier leaves the foreground.
final class PickedPhotoStore: @unchecked Sendable {
    static let shared = PickedPhotoStore()
    static let identifierPrefix = "picked:"

    struct Item: Sendable {
        var identifier: String
        var fileURL: URL
        var filename: String
        var uniformTypeIdentifier: String?
        var pixelWidth: Int
        var pixelHeight: Int
        var creationDate: Date?
    }

    private let lock = NSLock()
    private let fileManager: FileManager
    private let rootDirectory: URL
    private let metadataReader = ImageMetadataReader()
    private var orderedIdentifiers: [String] = []
    private var itemsByIdentifier: [String: Item] = [:]
    private var thumbnailsByIdentifier: [String: UIImage] = [:]

    init(fileManager: FileManager = .default, rootDirectory: URL? = nil) {
        self.fileManager = fileManager
        self.rootDirectory = rootDirectory ?? fileManager.temporaryDirectory
            .appendingPathComponent("PhotoCourierPicked", isDirectory: true)
    }

    static func isPickedIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(identifierPrefix)
    }

    var identifiers: [String] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIdentifiers
    }

    func item(for identifier: String) -> Item? {
        lock.lock()
        defer { lock.unlock() }
        return itemsByIdentifier[identifier]
    }

    func items(for identifiers: [String]) -> [Item] {
        lock.lock()
        defer { lock.unlock() }
        return identifiers.compactMap { itemsByIdentifier[$0] }
    }

    func thumbnail(for identifier: String) -> UIImage? {
        lock.lock()
        defer { lock.unlock() }
        return thumbnailsByIdentifier[identifier]
    }

    func clear() {
        lock.lock()
        orderedIdentifiers.removeAll(keepingCapacity: false)
        itemsByIdentifier.removeAll(keepingCapacity: false)
        thumbnailsByIdentifier.removeAll(keepingCapacity: false)
        lock.unlock()
        try? fileManager.removeItem(at: rootDirectory)
    }

    /// Replaces the current permissionless selection with newly loaded image payloads.
    @discardableResult
    func replace(with payloads: [(data: Data, contentType: UTType?)]) throws -> [String] {
        clear()
        guard !payloads.isEmpty else { return [] }

        try fileManager.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true,
            attributes: protectionAttributes
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = rootDirectory
        try mutableRoot.setResourceValues(values)

        var newOrder: [String] = []
        var newItems: [String: Item] = [:]
        var newThumbs: [String: UIImage] = [:]

        for (index, payload) in payloads.enumerated() {
            let uuid = UUID().uuidString.lowercased()
            let id = Self.identifierPrefix + uuid
            let info = metadataReader.basicInfo(data: payload.data, includeLocation: false)
            let uti = info.uniformTypeIdentifier ?? payload.contentType?.identifier ?? UTType.jpeg.identifier
            let ext = UTType(uti)?.preferredFilenameExtension ?? "jpg"
            let filename = String(format: "picked-%03d.%@", index + 1, ext)
            let fileURL = rootDirectory.appendingPathComponent("\(uuid).\(ext)")
            try payload.data.write(to: fileURL, options: [.atomic, .completeFileProtection])

            var pixelWidth = info.pixelWidth
            var pixelHeight = info.pixelHeight
            if let image = makeThumbnail(data: payload.data, maxEdge: 240) {
                newThumbs[id] = image
            }
            if (pixelWidth == 0 || pixelHeight == 0), let decoded = UIImage(data: payload.data)?.cgImage {
                pixelWidth = decoded.width
                pixelHeight = decoded.height
            }

            let item = Item(
                identifier: id,
                fileURL: fileURL,
                filename: filename,
                uniformTypeIdentifier: uti,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                creationDate: info.creationDate
            )
            newOrder.append(id)
            newItems[id] = item
        }

        lock.lock()
        orderedIdentifiers = newOrder
        itemsByIdentifier = newItems
        thumbnailsByIdentifier = newThumbs
        lock.unlock()
        return newOrder
    }

    func metadataRecord(
        for identifier: String,
        includeLocation: Bool,
        includeExtendedMetadata: Bool
    ) throws -> PhotoMetadataRecord {
        guard let item = item(for: identifier),
              let data = try? Data(contentsOf: item.fileURL)
        else {
            throw PhotoExportError.imageDataUnavailable
        }
        let info = metadataReader.basicInfo(data: data, includeLocation: includeLocation)
        var record = PhotoMetadataRecord(
            assetIdentifier: item.identifier,
            filename: item.filename,
            uniformTypeIdentifier: info.uniformTypeIdentifier ?? item.uniformTypeIdentifier,
            creationDate: info.creationDate ?? item.creationDate,
            modificationDate: nil,
            pixelWidth: info.pixelWidth > 0 ? info.pixelWidth : item.pixelWidth,
            pixelHeight: info.pixelHeight > 0 ? info.pixelHeight : item.pixelHeight,
            isFavorite: false,
            isHidden: false,
            mediaSubtypes: 0,
            sourceType: 0,
            latitude: includeLocation ? info.latitude : nil,
            longitude: includeLocation ? info.longitude : nil,
            altitude: includeLocation ? info.altitude : nil,
            horizontalAccuracy: nil
        )
        if includeExtendedMetadata {
            record.onDevice = true
            if let extended = try? metadataReader.read(data: data, includeLocation: includeLocation) {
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
            }
        }
        return record
    }

    func previewUIImage(for identifier: String, maximumEdgePixels: Int) -> UIImage? {
        guard let item = item(for: identifier),
              let data = try? Data(contentsOf: item.fileURL)
        else { return nil }
        return makeThumbnail(data: data, maxEdge: maximumEdgePixels)
    }

    private func makeThumbnail(data: Data, maxEdge: Int) -> UIImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return UIImage(data: data)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxEdge),
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return UIImage(data: data)
            }
            return UIImage(cgImage: cgImage)
        }
    }

    private var protectionAttributes: [FileAttributeKey: Any] {
        #if os(iOS)
        [.protectionKey: FileProtectionType.complete]
        #else
        [:]
        #endif
    }
}
