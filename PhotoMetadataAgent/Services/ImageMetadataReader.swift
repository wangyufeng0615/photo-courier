@preconcurrency import Photos
import Foundation
import ImageIO

struct ParsedBasicImageInfo: Sendable {
    var uniformTypeIdentifier: String?
    var pixelWidth: Int
    var pixelHeight: Int
    var creationDate: Date?
    var latitude: Double?
    var longitude: Double?
    var altitude: Double?
}

final class ImageMetadataReader: @unchecked Sendable {
    private let imageManager: PHImageManager

    init(imageManager: PHImageManager = .default()) {
        self.imageManager = imageManager
    }

    func read(
        asset: PHAsset,
        allowNetworkAccess: Bool,
        includeLocation: Bool = false
    ) async throws -> ExtendedImageMetadata {
        let data = try await imageData(asset: asset, allowNetworkAccess: allowNetworkAccess)
        return try read(data: data, includeLocation: includeLocation)
    }

    func read(
        data: Data,
        includeLocation: Bool = false
    ) throws -> ExtendedImageMetadata {
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
            else {
                throw PhotoExportError.imageDataUnavailable
            }

            if !includeLocation {
                properties.removeValue(forKey: kCGImagePropertyGPSDictionary as String)
            }

            let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            let auxiliary = properties[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]

            return ExtendedImageMetadata(
                uniformTypeIdentifier: CGImageSourceGetType(source) as String?,
                cameraMake: string(tiff[kCGImagePropertyTIFFMake as String]),
                cameraModel: string(tiff[kCGImagePropertyTIFFModel as String]),
                lensModel: string(exif[kCGImagePropertyExifLensModel as String])
                    ?? string(auxiliary[kCGImagePropertyExifAuxLensModel as String]),
                software: string(tiff[kCGImagePropertyTIFFSoftware as String]),
                dateTimeOriginal: string(exif[kCGImagePropertyExifDateTimeOriginal as String]),
                exposureTimeSeconds: number(exif[kCGImagePropertyExifExposureTime as String]),
                fNumber: number(exif[kCGImagePropertyExifFNumber as String]),
                isoSpeed: firstNumber(exif[kCGImagePropertyExifISOSpeedRatings as String]),
                focalLengthMM: number(exif[kCGImagePropertyExifFocalLength as String]),
                focalLength35MM: number(exif[kCGImagePropertyExifFocalLenIn35mmFilm as String]),
                exposureBiasEV: number(exif[kCGImagePropertyExifExposureBiasValue as String]),
                orientation: (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue,
                rawMetadata: JSONValue(any: properties)
            )
        }
    }

    func basicInfo(data: Data, includeLocation: Bool) -> ParsedBasicImageInfo {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
            else {
                return ParsedBasicImageInfo(uniformTypeIdentifier: nil, pixelWidth: 0, pixelHeight: 0, creationDate: nil, latitude: nil, longitude: nil, altitude: nil)
            }
            let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0
            let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0
            let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            let dateString = string(exif[kCGImagePropertyExifDateTimeOriginal as String])
                ?? string(exif[kCGImagePropertyExifDateTimeDigitized as String])
            let creationDate = dateString.flatMap(Self.parseEXIFDate)

            var latitude: Double?
            var longitude: Double?
            var altitude: Double?
            if includeLocation, let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any] {
                if var lat = number(gps[kCGImagePropertyGPSLatitude as String]) {
                    if string(gps[kCGImagePropertyGPSLatitudeRef as String])?.uppercased() == "S" { lat = -abs(lat) }
                    latitude = lat
                }
                if var lon = number(gps[kCGImagePropertyGPSLongitude as String]) {
                    if string(gps[kCGImagePropertyGPSLongitudeRef as String])?.uppercased() == "W" { lon = -abs(lon) }
                    longitude = lon
                }
                if var alt = number(gps[kCGImagePropertyGPSAltitude as String]) {
                    if (gps[kCGImagePropertyGPSAltitudeRef as String] as? NSNumber)?.intValue == 1 { alt = -abs(alt) }
                    altitude = alt
                }
            }

            return ParsedBasicImageInfo(
                uniformTypeIdentifier: CGImageSourceGetType(source) as String?,
                pixelWidth: width,
                pixelHeight: height,
                creationDate: creationDate,
                latitude: latitude,
                longitude: longitude,
                altitude: altitude
            )
        }
    }

    private static func parseEXIFDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }

    /// Cancellable, so leaving the app stops a long extended-metadata job at once instead of
    /// waiting for the current photo's data to finish loading.
    private func imageData(asset: PHAsset, allowNetworkAccess: Bool) async throws -> Data {
        let state = PhotoRequestState<Data>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = allowNetworkAccess
                options.version = .current
                options.deliveryMode = .highQualityFormat
                let requestIdentifier = imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        state.resolve(.failure(CancellationError()))
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        state.resolve(.failure(error))
                    } else if let data {
                        state.resolve(.success(data))
                    } else {
                        state.resolve(.failure(PhotoExportError.imageDataUnavailable))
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

    private func string(_ value: Any?) -> String? {
        value as? String
    }

    private func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private func firstNumber(_ value: Any?) -> Double? {
        if let number = number(value) { return number }
        if let values = value as? [NSNumber] { return values.first?.doubleValue }
        return nil
    }
}
