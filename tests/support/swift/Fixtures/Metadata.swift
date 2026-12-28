internal import Foundation
public import ImageIO

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImageMetadata {
    public static func ofBridge(at latitude: String) -> CGImageMetadata {
        let metadata = CGImageMetadataCreateMutable()
        [("exif:GPSLatitude", latitude), ("dc:title", "Bridge")].forEach { path, value in _ = CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString) }
        return metadata
    }
}
