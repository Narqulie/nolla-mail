import Foundation
import ImageIO

public enum Photo {
    /// The same picture without the place it was taken. Nil when the place cannot be taken out.
    public static func withoutPlace(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source) else { return data }
        guard hasPlace(data) else { return data }
        func write(_ fill: (CGImageDestination) -> Bool) -> Data? {
            let result = NSMutableData()
            guard let target = CGImageDestinationCreateWithData(result, type, 1, nil), fill(target), !hasPlace(result as Data) else { return nil }
            return result as Data
        }
        // The first way copies the picture without compressing it again. Without the metadata it would lose which side is up.
        return write { target in
            let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) as Any
            return CGImageDestinationCopyImageSource(target, source, [kCGImageMetadataShouldExcludeGPS: true, kCGImageDestinationMetadata: metadata] as CFDictionary, nil)
        } ?? write { target in
            // PNG takes only this one, and loses nothing by it.
            CGImageDestinationAddImageFromSource(target, source, 0, [kCGImagePropertyGPSDictionary: kCFNull as Any] as CFDictionary)
            return CGImageDestinationFinalize(target)
        }
    }

    /// The same picture in a format that every mail app shows, the same side up.
    public static func jpeg(_ data: Data) -> Data? {
        let result = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let target = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(target, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(target) ? result as Data : nil
    }

    static func hasPlace(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
    }
}
