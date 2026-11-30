import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Keeps a mirror pane's webview → host line under the server's limit by shrinking its images.
///
/// The webview puts a pasted image into its message unscaled, and `MirrorServer` drops the
/// connection on a line over `NDJSONLineBuffer.maxLineBytes`: a 14.1 MB CleanShot PNG did that
/// on every send (2026-11-30). Only a line over the limit is touched. Below it the CLI does its
/// own downsampling, which also tells the model the original size, and a pre-shrunk image
/// would lose that note. The limits are the CLI's defaults (2.1.332: `maxWidth: 2000,
/// maxHeight: 2000, targetRawSize: 3932160`).
enum MirrorOutboundImages {
    static let maxDimension = 2000
    static let targetRawBytes = 3_932_160

    enum Outbound: Equatable {
        /// The bytes to put on the socket, newline included.
        case send(Data)
        /// Still over the server's limit after shrinking; sending it would cost the connection.
        case tooBig(bytes: Int)
    }

    /// What a mirror pane sends for one serialized line: as is when it fits
    /// `NDJSONLineBuffer.maxLineBytes` (measured without the newline), else shrunk, else refused.
    static func outboundLine(_ line: Data) -> Outbound {
        var out = line.count <= NDJSONLineBuffer.maxLineBytes ? line : shrinking(line: line)
        guard out.count <= NDJSONLineBuffer.maxLineBytes else { return .tooBig(bytes: out.count) }
        out.append(0x0A)
        return .send(out)
    }

    /// `line` with every base64 image over the CLI's limits shrunk, or `line` unchanged.
    static func shrinking(line: Data) -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: line) else { return line }
        var changed = false
        let rewritten = walk(object, changed: &changed)
        guard changed, let data = try? JSONSerialization.data(withJSONObject: rewritten) else { return line }
        return data
    }

    private static func walk(_ value: Any, changed: inout Bool) -> Any {
        if var dict = value as? [String: Any] {
            if dict["type"] as? String == "image", var source = dict["source"] as? [String: Any],
               source["type"] as? String == "base64",
               let base64 = source["data"] as? String, let mediaType = source["media_type"] as? String {
                if let shrunk = shrink(base64: base64, mediaType: mediaType) {
                    source["data"] = shrunk.base64
                    source["media_type"] = shrunk.mediaType
                    dict["source"] = source
                    changed = true
                }
                return dict
            }
            for (key, child) in dict { dict[key] = walk(child, changed: &changed) }
            return dict
        }
        if let array = value as? [Any] {
            return array.map { walk($0, changed: &changed) }
        }
        return value
    }

    struct Shrunk: Equatable {
        let base64: String
        let mediaType: String
    }

    /// Scaled to `maxDimension` and re-encoded: PNG input stays PNG if that fits `targetRawBytes`
    /// and is smaller, otherwise the smaller of JPEG (transparency on white) and PNG. Nil when
    /// nothing needs doing, the image is animated or not png/jpeg/webp, or nothing gets smaller.
    static func shrink(base64: String, mediaType: String) -> Shrunk? {
        guard ["image/png", "image/jpeg", "image/webp"].contains(mediaType),
              let raw = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(raw as CFData, nil),
              // An animated PNG or WebP keeps its frames; a multi-image (MPO) JPEG is still a photo.
              mediaType == "image/jpeg" || CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let longest = max(width, height)
        guard longest > maxDimension || raw.count > targetRawBytes else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(longest, maxDimension),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let png = mediaType == "image/png" ? encode(image, as: .png) : nil
        if let png, png.count <= targetRawBytes, png.count < raw.count {
            return Shrunk(base64: png.base64EncodedString(), mediaType: "image/png")
        }
        if let jpeg = encode(image, as: .jpeg, quality: 0.85), jpeg.count < min(raw.count, png?.count ?? .max) {
            return Shrunk(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg")
        }
        if let png, png.count < raw.count {
            return Shrunk(base64: png.base64EncodedString(), mediaType: "image/png")
        }
        return nil
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
