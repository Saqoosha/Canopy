import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shrinks the base64 images in a webview → host line before a mirror pane sends it.
///
/// The webview puts a pasted image into its message as the file's own bytes, unscaled. A
/// 4516×2984 CleanShot PNG was 14.1 MB, 18.8 MB as base64, and the daemon's `MirrorServer`
/// drops a connection on any line over `NDJSONLineBuffer.maxLineBytes` (16 MiB), so the pane
/// lost its session on every send (2026-11-30).
///
/// Nothing is lost by shrinking here: the CLI downsamples an image past its own limits before
/// the API sees it, and only the shrunk copy reaches the transcript. The limits below are the
/// CLI's defaults (2.1.332: `maxWidth: 2000, maxHeight: 2000, targetRawSize: 3932160`); a model
/// with tighter `image_limits` is still handled by the CLI.
enum MirrorOutboundImages {
    static let maxDimension = 2000
    static let targetRawBytes = 3_932_160
    /// A line below this holds no image worth shrinking, so it is sent without being parsed.
    static let scanThreshold = 1 << 20

    /// `line` with every oversized base64 image in it shrunk, or `line` unchanged.
    static func shrinking(line: Data) -> Data {
        guard line.count >= scanThreshold,
              let object = try? JSONSerialization.jsonObject(with: line) else { return line }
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

    /// The image scaled to fit `maxDimension` and re-encoded: as PNG when a PNG still fits
    /// `targetRawBytes`, else as JPEG (ImageIO writes
    /// transparent pixels as white; the probe checks it). Nil when the image is within both limits, is a
    /// type this does not re-encode (GIF keeps its frames), or does not decode.
    static func shrink(base64: String, mediaType: String) -> Shrunk? {
        guard ["image/png", "image/jpeg", "image/webp"].contains(mediaType),
              let raw = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(raw as CFData, nil),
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
        if mediaType == "image/png", let png = encode(image, as: .png), png.count <= targetRawBytes {
            return Shrunk(base64: png.base64EncodedString(), mediaType: "image/png")
        }
        guard let jpeg = encode(image, as: .jpeg, quality: 0.85), jpeg.count < raw.count else { return nil }
        return Shrunk(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg")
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
