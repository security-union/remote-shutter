//
//  CaptureSyncMetadata.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Alignment metadata attached to every clip and photo captured in a multicam
/// director session. Each camera saves full-res media locally; these fields
/// are what let any editor (CapCut, FCP, Resolve) line the angles up without
/// the files ever leaving the phones.
///
/// The `anchorMillis` timestamp is the scheduled fire time on the *director's*
/// clock, so it is identical across all N cameras' clips for one capture —
/// that shared value is the alignment key. `clockOffsetMillis`/
/// `roundTripMillis` record how good this camera's clock estimate was when it
/// fired (a quality hint, not part of alignment).
struct CaptureSyncMetadata: Codable, Equatable {
    /// One per multicam rig session (director generates it).
    let sessionID: String
    /// One per shutter press / record start, shared by every camera in the rig.
    let captureID: String
    /// This camera's 1-based place among the cameras in the shot.
    let cameraIndex: Int
    /// Scheduled fire time in ms on the director's clock — the alignment key.
    let anchorMillis: UInt64
    /// This camera's clock minus the director's when the shot was sent (ms),
    /// as the director measured it. A synced recording pins its first frame
    /// to the director's clock with it (`ClipSync`).
    let clockOffsetMillis: Int64
    /// RTT of the offset estimate (ms); smaller = tighter sync.
    let roundTripMillis: Int64
    /// The file's name without extension, as the director composed it
    /// (`CaptureFileName`). Every copy of this shot's file carries it.
    let fileName: String
    /// The shot's instant on the director's wall clock, in ms since 1970: the
    /// date and time in `fileName` as a number. Identical on every camera in
    /// the shot, so it ties the angles together even after a file is renamed.
    let firedAtUnixMillis: UInt64

    /// QuickTime metadata keys, reverse-DNS in the `mdta` keyspace.
    enum QuickTimeKey {
        static let anchor = "com.remoteshutter.syncAnchorMs"
        static let capture = "com.remoteshutter.captureId"
        static let session = "com.remoteshutter.sessionId"
        static let offset = "com.remoteshutter.clockOffsetMs"
        static let firedAt = "com.remoteshutter.firedAtUnixMs"
    }

    /// Items for `AVAssetWriter.metadata` so the values travel inside the
    /// .mov itself and survive export/AirDrop.
    func quickTimeMetadataItems() -> [AVMetadataItem] {
        [
            Self.item(key: QuickTimeKey.anchor, value: NSNumber(value: anchorMillis)),
            Self.item(key: QuickTimeKey.capture, value: captureID as NSString),
            Self.item(key: QuickTimeKey.session, value: sessionID as NSString),
            Self.item(key: QuickTimeKey.offset, value: NSNumber(value: clockOffsetMillis)),
            Self.item(key: QuickTimeKey.firedAt, value: NSNumber(value: firedAtUnixMillis)),
        ]
    }

    /// JSON blob for the photo path (EXIF UserComment) and the Documents
    /// sidecar. Sorted keys so output is deterministic and testable.
    func jsonString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func fromJSONString(_ string: String) -> CaptureSyncMetadata? {
        guard let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CaptureSyncMetadata.self, from: data)
    }

    /// Re-encode `imageData` with this shot's sync fields embedded in EXIF, so
    /// the alignment travels inside the photo itself (survives export/AirDrop).
    /// The alignment key (`anchorMillis`) rides in `UserComment` as opaque JSON;
    /// `DateTimeOriginal`/`SubSecTimeOriginal` are the camera's **wall clock at
    /// capture** (`capturedAt`) — EXIF's meaning is "when the photo was taken",
    /// and `anchorMillis` is monotonic uptime, not a wall-clock date. Format
    /// (JPEG/HEIC) is preserved. Returns the original data unchanged if
    /// re-encoding isn't possible, so a stamping failure never costs the photo.
    func stamped(_ imageData: Data, capturedAt: Date = Date()) -> Data {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let type = CGImageSourceGetType(source) else { return imageData }

        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]) ?? [:]
        var exif = (properties[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]

        if let json = jsonString() {
            exif[kCGImagePropertyExifUserComment] = json
        }
        exif[kCGImagePropertyExifDateTimeOriginal] = Self.exifDateFormatter.string(from: capturedAt)
        let subsec = Int((capturedAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 1000)
        exif[kCGImagePropertyExifSubsecTimeOriginal] = String(format: "%03d", subsec)
        properties[kCGImagePropertyExifDictionary] = exif

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            output, type, 1, nil) else { return imageData }
        CGImageDestinationAddImageFromSource(dest, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return imageData }
        return output as Data
    }

    /// A Photos `originalFilename` for this shot, e.g.
    /// `RS_Drums_20261125-214103_b4cf3ac2.heic`.
    func photoFilename(isHEIC: Bool) -> String {
        CaptureFileName.photo(fileName, isHEIC: isHEIC)
    }

    /// A Photos `originalFilename` for this clip, e.g.
    /// `RS_Drums_20261125-214103_b4cf3ac2.mov`.
    func videoFilename() -> String { "\(fileName).mov" }

    /// EXIF wants `yyyy:MM:dd HH:mm:ss` in the local zone.
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func item(key: String, value: NSCopying & NSObjectProtocol) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataItem.identifier(forKey: key, keySpace: .quickTimeMetadata)
        item.keySpace = .quickTimeMetadata
        item.key = key as NSString
        item.value = value
        return item
    }
}

/// The name of a file shot by a multicam rig, and the only place one is built.
///
/// `RS_<Name>_<YYYYMMDD>-<HHMMSS>_<Nonce>`, e.g.
/// `RS_Guitar_20261125-214103_b4cf3ac2`. The director composes it and sends
/// it with the shot; cameras write what they are told, so a rig cannot produce
/// two formats, clocks or time zones for one shot.
///
/// Sorting a folder by name groups each angle (the camera leads) and puts its
/// shots in shooting order. The date and time is what one shot's files share
/// across cameras. The nonce is drawn fresh for every file, so two cameras
/// with the same name never write the same file name. The fields are always
/// all present, in this order.
enum CaptureFileName {
    /// Marks the file as shot with this app. Constant, so it never changes the sort.
    static let prefix = "RS_"
    /// Stands in for a camera name with nothing usable in it.
    static let unnamedCamera = "Camera"

    /// - Parameters:
    ///   - cameraName: the camera's advertised name, as the owner typed it.
    ///   - firedAt: the shot's instant on the director's wall clock.
    ///   - timeZone: the director's zone, so the name matches the clock on the wall.
    ///   - nonce: one per file. Only tests pass their own.
    static func make(cameraName: String, firedAt: Date, timeZone: TimeZone = .current,
                     nonce: String = CaptureFileName.nonce()) -> String {
        let name = component(cameraName)
        let stamp = stampFormatter(timeZone).string(from: firedAt)
        return "\(prefix)\(name.isEmpty ? unnamedCamera : name)_\(stamp)_\(nonce)"
    }

    /// The camera name and the date-and-time stamp of a name `make` built.
    /// The stamp is what every angle of a take shares. Nil for any other
    /// name, including the ones older versions of the app wrote.
    static func parts(of name: String) -> (cameraName: String, stamp: String)? {
        let fields = name.split(separator: "_", omittingEmptySubsequences: false)
        guard isValid(name), fields.count == 4, date(ofStamp: String(fields[2])) != nil else { return nil }
        return (String(fields[1]), String(fields[2]))
    }

    /// The name of the one video or picture a shot's angles are stitched into. It has
    /// no camera in it, so `parts` does not read it as an angle of the take.
    static func stitched(stamp: String) -> String { "\(prefix)Shot_\(stamp)" }

    /// The instant a stamp names, read in `timeZone`.
    static func date(ofStamp stamp: String, timeZone: TimeZone = .current) -> Date? {
        stampFormatter(timeZone).date(from: stamp)
    }

    private static func stampFormatter(_ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }

    /// Eight random hex characters. Two files only clash if they share a
    /// camera name, a second and this: one chance in four billion.
    static func nonce() -> String {
        String(format: "%08x", UInt32.random(in: .min ... .max))
    }

    /// Whether `name` is one this type could have made: the mark, then letters,
    /// digits, hyphens and underscores only. The camera checks it before
    /// writing a name that arrived over the wire.
    static func isValid(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), name.count <= maxLength else { return false }
        return name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    /// The photo's file name: `name` plus the extension for its format.
    static func photo(_ name: String, isHEIC: Bool) -> String {
        "\(name).\(isHEIC ? "heic" : "jpg")"
    }

    /// A device name made safe for a filename on any desktop: letters and
    /// digits kept, every other run of characters becomes one hyphen.
    static func component(_ name: String) -> String {
        var result = ""
        var pendingHyphen = false
        for scalar in name.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingHyphen && !result.isEmpty { result.append("-") }
                pendingHyphen = false
                result.unicodeScalars.append(scalar)
            } else {
                pendingHyphen = true
            }
        }
        // A cut that lands just after a hyphen would leave it dangling.
        let cut = String(result.prefix(DeviceNamePreference.maxLength))
        return cut.hasSuffix("-") ? String(cut.dropLast()) : cut
    }

    /// Longer than any name `make` produces; shorter than any file system's limit.
    private static let maxLength = 96
}
