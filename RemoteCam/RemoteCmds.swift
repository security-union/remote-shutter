//
//  RemoteCmds.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 10/7/20.
//  Copyright © 2020 Security Union. All rights reserved.
//

import Foundation
import MPCCompat
import Stormo
import UIKit
import AVFoundation


func getDeviceInfo() -> (Int, String, String) {
    if let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
       let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
        return (Int(bundleVersion) ?? 0, shortVersion, UIDevice.current.model)
    } else {
        return (0, "0", "UNKNOWN")
    }
}

public class RemoteCmd: Message, @unchecked Sendable {

    public class StartRecordingVideo: RemoteCmd, @unchecked Sendable {
        public override init(sender: AnyObject?) {
            super.init(sender: sender)
        }
    }

    /// Camera -> remote: recording started (or failed to). Success/error
    /// only — the running timer is driven by `CameraStateReport` ticks.
    /// A refusal with a fixed cause travels as `refusal`, which the remote
    /// words in its own language; `error` carries any other failure's text.
    public class StartRecordingVideoAck: RemoteCmd, @unchecked Sendable {
        let error: Error?
        let refusal: RemoteShutter_RefusalReason

        public override init(sender: AnyObject?) {
            self.error = nil
            self.refusal = .unknown
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, error: Error?) {
            self.error = error
            self.refusal = .unknown
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, refusal: RemoteShutter_RefusalReason) {
            self.error = nil
            self.refusal = refusal
            super.init(sender: sender)
        }

        var isAccepted: Bool { error == nil && refusal == .unknown }
        /// Why the start failed, in this device's language; nil when accepted.
        var failureMessage: String? { refusal.localizedMessage ?? error?._domain }
    }

    public class StopRecordingVideo: RemoteCmd, @unchecked Sendable {
        let sendMediaToPeer: Bool

        public override init(sender: AnyObject?) {
            self.sendMediaToPeer = false
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, sendMediaToPeer: Bool) {
            self.sendMediaToPeer = sendMediaToPeer
            super.init(sender: sender)
        }
    }

    public class StopRecordingVideoAck: RemoteCmd, @unchecked Sendable {
        public override init(sender: AnyObject? = nil) {
            super.init(sender: sender)
        }
    }

    /// The stop protocol's terminal message (StopRecordingVideo → Ack →
    /// this): "the take is over", with the failure if there was one. It never
    /// carries the clip — a finished movie streams disk-to-disk as a resource
    /// transfer (`UICmd.SendVideoResource` on the camera, the director's
    /// `didFinishReceivingResource` → library import on the remote) — so a
    /// multi-gigabyte 4K take never passes through memory on either device.
    public class StopRecordingVideoResp: Message, @unchecked Sendable {
        let error: Error?

        public init(sender: AnyObject? = nil, error: Error? = nil) {
            self.error = error
            super.init(sender: sender)
        }
    }

    public class TakePic: RemoteCmd, @unchecked Sendable {
        let sendMediaToPeer: Bool

        public override init(sender: AnyObject?) {
            self.sendMediaToPeer = false
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, sendMediaToPeer: Bool) {
            self.sendMediaToPeer = sendMediaToPeer
            super.init(sender: sender)
        }
    }

    public class TakePicAck: Message, @unchecked Sendable {
        public override init(sender: AnyObject?) {
            super.init(sender: sender)
        }
    }

    public class TakePicResp: Message, @unchecked Sendable {
        let pic: Data?
        let error: Error?
        /// The name (no extension) the camera saved this still under, when the
        /// director named the shot. It comes back with the still so the
        /// director saves its copy under the same name without remembering it.
        let fileName: String?

        public init(sender: AnyObject?, pic: Data) {
            self.pic = pic
            self.error = nil
            self.fileName = nil
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, pic: Data?, error: Error?, fileName: String? = nil) {
            self.pic = pic
            self.error = error
            self.fileName = fileName
            super.init(sender: sender)
        }

        public init(sender: AnyObject?, error: Error) {
            self.pic = nil
            self.error = error
            self.fileName = nil
            super.init(sender: sender)
        }
    }

    /// Payload format of a streamed preview frame. Mirrors the wire enum
    /// `RemoteShutter_StreamCodec`; frames from peers that predate the field
    /// arrive as `.jpeg`. `.hevc` is reserved for the video-codec follow-up.
    /// `.vp9` is a stateful video stream (videocall-codecs): keyframe first,
    /// then inter frames in order — used on the Watch preview channel.
    public enum StreamCodec {
        case jpeg
        case hevc
        case heic
        case vp9
    }

    public class SendFrame: Message, @unchecked Sendable {
        public let data: Data
        public let fps: NSInteger
        public let camPosition: AVCaptureDevice.Position
        public let camOrientation: UIInterfaceOrientation
        public let codec: StreamCodec
        public let sequenceNumber: UInt32

        init(data: Data,
             sender: AnyObject?,
             fps: NSInteger,
             camPosition: AVCaptureDevice.Position,
             camOrientation: UIInterfaceOrientation,
             codec: StreamCodec = .jpeg,
             sequenceNumber: UInt32 = 0) {
            self.data = data
            self.fps = fps
            self.camPosition = camPosition
            self.camOrientation = camOrientation
            self.codec = codec
            self.sequenceNumber = sequenceNumber
            super.init(sender: sender)
        }
    }

    public class RequestFrame: Message, @unchecked Sendable {
        public override init(sender: AnyObject?) {
            super.init(sender: sender)
        }
    }

    /// Monitor -> camera: force the next VP9 preview frame to be a keyframe so a
    /// desynced decoder (joined mid-stream, dropped a delta frame) can re-sync
    /// without waiting for the camera's periodic keyframe. The monitor only
    /// sends this after it has received at least one VP9 frame, which proves the
    /// peer is a VP9-speaking build — old decoders read the unknown action as
    /// TakePicture, so the gate mirrors the SelectCameraDevice precedent.
    public class RequestKeyframe: Message, @unchecked Sendable {
        public override init(sender: AnyObject?) {
            super.init(sender: sender)
        }
    }

    /// Director → camera: clock-offset probe. `t0Millis` is the director's
    /// monotonic clock at send; the camera answers immediately with a
    /// `ClockSyncPong` echoing it. Only sent to peers advertising
    /// `supportsMulticam` (an old peer would decode it as Unknown and drop it).
    public class ClockSyncPing: Message, @unchecked Sendable {
        public let t0Millis: UInt64
        init(t0Millis: UInt64, sender: AnyObject? = nil) {
            self.t0Millis = t0Millis
            super.init(sender: sender)
        }
    }

    /// Camera → director: answer to `ClockSyncPing`. Echoes the director's
    /// `t0Millis` (so the director can compute RTT against its own clock) and
    /// carries the camera's monotonic clock at receipt — the pair the
    /// director's `ClockOffsetEstimator` turns into an offset sample.
    public class ClockSyncPong: Message, @unchecked Sendable {
        public let echoT0Millis: UInt64
        public let cameraClockMillis: UInt64
        init(echoT0Millis: UInt64, cameraClockMillis: UInt64, sender: AnyObject? = nil) {
            self.echoT0Millis = echoT0Millis
            self.cameraClockMillis = cameraClockMillis
            super.init(sender: sender)
        }
    }

    /// Director → camera: fire the shutter at `fireAtCameraClockMillis`, a
    /// wall-clock instant already translated into this camera's own
    /// `SyncClock` domain (the director applied the per-camera offset), so all
    /// cameras expose together. `anchorMillis` is the same instant in the
    /// director's clock — identical across every camera in the shot, so it is
    /// the alignment key each clip is stamped with. Only sent to peers that
    /// advertised `supportsMulticam`. `fileName` is the name the camera saves
    /// the still under, composed by the director (`CaptureFileName`), and
    /// `firedAtUnixMillis` is the date and time in that name as a number.
    /// `sendMediaToPeer` is the director's "Send Media to Remote" setting (the
    /// same `send_to_remote` parameter `TakePic` carries): whether the camera
    /// returns the still.
    public class ScheduledCapture: Message, @unchecked Sendable {
        public let fireAtCameraClockMillis: UInt64
        public let anchorMillis: UInt64
        public let captureId: String
        public let sessionId: String
        public let cameraIndex: Int
        public let fileName: String
        public let firedAtUnixMillis: UInt64
        public let sendMediaToPeer: Bool

        public init(fireAtCameraClockMillis: UInt64,
                    anchorMillis: UInt64,
                    captureId: String,
                    sessionId: String,
                    cameraIndex: Int,
                    fileName: String,
                    firedAtUnixMillis: UInt64,
                    sendMediaToPeer: Bool = true,
                    sender: AnyObject? = nil) {
            self.fireAtCameraClockMillis = fireAtCameraClockMillis
            self.anchorMillis = anchorMillis
            self.captureId = captureId
            self.sessionId = sessionId
            self.cameraIndex = cameraIndex
            self.fileName = fileName
            self.firedAtUnixMillis = firedAtUnixMillis
            self.sendMediaToPeer = sendMediaToPeer
            super.init(sender: sender)
        }
    }

    /// Camera → director: the scheduled capture was accepted (or refused). Sent
    /// immediately on receipt — before the shutter actually fires — so the
    /// director can aggregate acks without waiting for N photos. `error` set =
    /// the camera could not schedule it (wrong state, fire time long past).
    public class ScheduledCaptureAck: Message, @unchecked Sendable {
        public let captureId: String
        public let error: Error?

        public init(captureId: String, error: Error? = nil, sender: AnyObject? = nil) {
            self.captureId = captureId
            self.error = error
            super.init(sender: sender)
        }
    }

    /// Director → camera: begin recording at `fireAtCameraClockMillis` (this
    /// camera's clock domain), so every camera rolls together. Same fields and
    /// meaning as `ScheduledCapture`. Only sent to `supportsMulticam` peers.
    public class ScheduledStartRecording: Message, @unchecked Sendable {
        public let fireAtCameraClockMillis: UInt64
        public let anchorMillis: UInt64
        public let captureId: String
        public let sessionId: String
        public let cameraIndex: Int
        public let fileName: String
        public let firedAtUnixMillis: UInt64

        public init(fireAtCameraClockMillis: UInt64, anchorMillis: UInt64,
                    captureId: String, sessionId: String, cameraIndex: Int,
                    fileName: String, firedAtUnixMillis: UInt64, sender: AnyObject? = nil) {
            self.fireAtCameraClockMillis = fireAtCameraClockMillis
            self.anchorMillis = anchorMillis
            self.captureId = captureId
            self.sessionId = sessionId
            self.cameraIndex = cameraIndex
            self.fileName = fileName
            self.firedAtUnixMillis = firedAtUnixMillis
            super.init(sender: sender)
        }
    }

    /// Director → camera: stop recording at the fire instant, so clip lengths
    /// line up across the rig. Reuses the same params (index/anchor unused);
    /// the clip keeps the name its start gave it.
    /// `sendMediaToPeer` is the director's "Send Media to Remote" setting (the
    /// same `send_to_remote` parameter `StopRecordingVideo` carries): whether
    /// the camera pushes the finished clip back.
    public class ScheduledStopRecording: Message, @unchecked Sendable {
        public let fireAtCameraClockMillis: UInt64
        public let anchorMillis: UInt64
        public let captureId: String
        public let sessionId: String
        public let cameraIndex: Int
        public let sendMediaToPeer: Bool

        public init(fireAtCameraClockMillis: UInt64, anchorMillis: UInt64,
                    captureId: String, sessionId: String, cameraIndex: Int,
                    sendMediaToPeer: Bool = true,
                    sender: AnyObject? = nil) {
            self.fireAtCameraClockMillis = fireAtCameraClockMillis
            self.anchorMillis = anchorMillis
            self.captureId = captureId
            self.sessionId = sessionId
            self.cameraIndex = cameraIndex
            self.sendMediaToPeer = sendMediaToPeer
            super.init(sender: sender)
        }
    }

    /// Camera → director: the scheduled record start/stop was accepted (or
    /// refused). Immediate, like `ScheduledCaptureAck`; `isStop` distinguishes
    /// the two so the director's start/stop aggregation stay separate.
    public class ScheduledRecordingAck: Message, @unchecked Sendable {
        public let captureId: String
        public let isStop: Bool
        public let error: Error?
        /// A refusal with a fixed cause; the remote words it in its own language.
        public let refusal: RemoteShutter_RefusalReason

        public init(captureId: String, isStop: Bool, error: Error? = nil,
                    refusal: RemoteShutter_RefusalReason = .unknown,
                    sender: AnyObject? = nil) {
            self.captureId = captureId
            self.isStop = isStop
            self.error = error
            self.refusal = refusal
            super.init(sender: sender)
        }

        var isAccepted: Bool { error == nil && refusal == .unknown }
        /// Why the camera refused, in this device's language; nil when accepted.
        var failureMessage: String? { refusal.localizedMessage ?? error?._domain }
    }

    /// Director → camera: reconfigure the live preview encoder for tiered
    /// multicam previews (the focused lane full-size, the rest thumbnails).
    /// Only sent to `supportsMulticam` peers.
    public class SetStreamProfile: Message, @unchecked Sendable {
        public let maxLongEdge: Int
        public let bitrateKbps: Int
        public let fps: Int

        public init(maxLongEdge: Int, bitrateKbps: Int, fps: Int, sender: AnyObject? = nil) {
            self.maxLongEdge = maxLongEdge
            self.bitrateKbps = bitrateKbps
            self.fps = fps
            super.init(sender: sender)
        }
    }

    /// Director → camera: re-send the clip for `captureId` — the auto-collect
    /// retry after a failed transfer. The camera keeps its last multicam clip
    /// until collected, so it can honor this.
    public class RequestVideoResend: Message, @unchecked Sendable {
        public let captureId: String
        public init(captureId: String, sender: AnyObject? = nil) {
            self.captureId = captureId
            super.init(sender: sender)
        }
    }

    public class OnFrame: Message, @unchecked Sendable {
        public let data: Data
        public let peerId: MCPeerID
        public let fps: NSInteger
        public let camPosition: AVCaptureDevice.Position
        public let camOrientation: UIInterfaceOrientation
        public let codec: StreamCodec
        public let sequenceNumber: UInt32

        init(data: Data,
             sender: AnyObject?,
             peerId: MCPeerID,
             fps: NSInteger,
             camPosition: AVCaptureDevice.Position,
             camOrientation: UIInterfaceOrientation,
             codec: StreamCodec = .jpeg,
             sequenceNumber: UInt32 = 0) {
            self.camPosition = camPosition
            self.data = data
            self.peerId = peerId
            self.fps = fps
            self.camOrientation = camOrientation
            self.codec = codec
            self.sequenceNumber = sequenceNumber
            super.init(sender: sender)
        }
    }

    // MARK: - Zoom Remote Commands

    public class SetZoom: Message, @unchecked Sendable {
        public let zoomFactor: CGFloat

        public init(zoomFactor: CGFloat) {
            self.zoomFactor = zoomFactor
            super.init(sender: nil)
        }
    }

    // MARK: - Exposure Remote Commands

    /// Director -> camera: Auto (with an EV bias) or Manual (shutter + ISO).
    /// The camera clamps into its active format's range and answers, like
    /// every control command, with its full state. Only sent to a camera
    /// whose state carries an `exposure` block.
    public class SetExposure: Message, @unchecked Sendable {
        public let intent: ExposureIntent

        public init(intent: ExposureIntent) {
            self.intent = intent
            super.init(sender: nil)
        }
    }

    // MARK: - Focus Remote Commands

    /// Monitor -> camera: set the focus/exposure point of interest. `x`/`y` are
    /// normalized (0..1) in the monitor's upright-display image space, origin
    /// top-left. Fire-and-forget: the camera no-ops if the active device does
    /// not support a focus point. Only sent to peers that advertised
    /// `CameraCapabilitiesResp.supportsFocusPoint` (old decoders read the
    /// unknown action as `TakePicture`).
    public class FocusAtPoint: Message, @unchecked Sendable {
        public let x: Float
        public let y: Float

        public init(x: Float, y: Float) {
            self.x = x
            self.y = y
            super.init(sender: nil)
        }
    }

    /// "I am leaving on purpose." Sent by whichever side ends the session
    /// deliberately, so the peer stops reconnecting instead of chasing a
    /// session nobody is coming back to. Fire-and-forget: an unplanned
    /// disconnect simply never carries it, and the peer retries as usual.
    public class EndSession: Message, @unchecked Sendable {
        public init() {
            super.init(sender: nil)
        }
    }

    // MARK: - Camera Preview Mode Remote Commands

    /// Monitor -> camera: set the camera device's local-preview mode (on /
    /// standby). Standby stops the camera's own on-screen preview only — the
    /// capture session and the frames streamed back to the monitor are
    /// unaffected. Only sent to peers that advertised
    /// `CameraCapabilitiesResp.supportsPreviewMode` (old decoders read the
    /// unknown action as its enum default).
    public class SetCameraPreviewMode: Message, @unchecked Sendable {
        public let mode: CameraPreviewMode

        public init(mode: CameraPreviewMode) {
            self.mode = mode
            super.init(sender: nil)
        }
    }


    // MARK: - Camera Capabilities Structure

    public struct CameraInfo: Codable, Equatable {
        public let availableLenses: [CameraLensType]
        public let hasFlash: Bool
        public let hasTorch: Bool
        public let zoomCapabilities: [Int: ZoomRange] // CameraLensType.rawValue -> ZoomRange
        public let supportedResolutions: [VideoResolution]
        public let supportedFrameRates: [VideoFrameRate]
        public let resolutionFrameRates: [Int: [VideoFrameRate]] // VideoResolution.rawValue -> supported FPS
        /// Stamped per message from the live photo output (`withPhotoSupport`).
        public var supportsHEIF: Bool
        public var supportsHDR: Bool
        public let zoomStops: [CGFloat] // Hardware zoom factors for each stop (e.g., [1.0, 2.0, 6.0])
        public let wideAngleZoomFactor: CGFloat // Hardware zoom factor for the wide-angle camera (the "1x" reference)

        public init(availableLenses: [CameraLensType], hasFlash: Bool, hasTorch: Bool,
                    zoomCapabilities: [CameraLensType: ZoomRange],
                    supportedResolutions: [VideoResolution] = [.hd1080p],
                    supportedFrameRates: [VideoFrameRate] = [.fps30],
                    resolutionFrameRates: [VideoResolution: [VideoFrameRate]] = [:],
                    supportsHEIF: Bool = false,
                    supportsHDR: Bool = false,
                    zoomStops: [CGFloat] = [1.0],
                    wideAngleZoomFactor: CGFloat = 1.0) {
            self.availableLenses = availableLenses
            self.hasFlash = hasFlash
            self.hasTorch = hasTorch
            self.zoomCapabilities = Dictionary(uniqueKeysWithValues: zoomCapabilities.map { key, value in (key.rawValue, value) })
            self.supportedResolutions = supportedResolutions
            self.supportedFrameRates = supportedFrameRates
            self.resolutionFrameRates = Dictionary(uniqueKeysWithValues: resolutionFrameRates.map { key, value in (key.rawValue, value) })
            self.supportsHEIF = supportsHEIF
            self.supportsHDR = supportsHDR
            self.zoomStops = zoomStops
            self.wideAngleZoomFactor = wideAngleZoomFactor
        }

        /// This profile with the photo-format capability set from the live
        /// `AVCapturePhotoOutput`, which only reports codecs once attached to a
        /// session with a video source.
        public func withPhotoSupport(heif: Bool, hdr: Bool) -> CameraInfo {
            var copy = self
            copy.supportsHEIF = heif
            copy.supportsHDR = hdr
            return copy
        }

        public func getZoomCapabilities() -> [CameraLensType: ZoomRange] {
            return Dictionary(uniqueKeysWithValues: zoomCapabilities.compactMap { (rawValue, range) in
                guard let lensType = CameraLensType(rawValue: rawValue) else { return nil }
                return (lensType, range)
            })
        }

        public func getResolutionFrameRates() -> [VideoResolution: [VideoFrameRate]] {
            return Dictionary(uniqueKeysWithValues: resolutionFrameRates.compactMap { (rawValue, rates) in
                guard let resolution = VideoResolution(rawValue: rawValue) else { return nil }
                return (resolution, rates)
            })
        }
    }

    public struct ZoomRange: Codable, Equatable {
        public let minZoom: CGFloat
        public let maxZoom: CGFloat

        public init(minZoom: CGFloat, maxZoom: CGFloat) {
            self.minZoom = minZoom
            self.maxZoom = maxZoom
        }
    }

    // MARK: - Camera Device List (N cameras; Macs have no front/back pair)

    /// One selectable camera on the camera peer, as advertised in
    /// `CameraCapabilitiesResp.cameraDevices`. An empty device list means the
    /// peer predates device selection — the monitor must not send
    /// `SelectCameraDevice` to it.
    public struct CameraDeviceEntry: Codable, Equatable {
        public let uniqueID: String
        public let localizedName: String
        /// AVCaptureDevice.Position.rawValue; `.unspecified` is preserved here
        /// (the wire carries Back + has_unspecified_position for old peers).
        public let positionRaw: Int
        public let isActive: Bool
        /// Connected but delivering no frames (Mac clamshell built-in camera):
        /// pickers show it grayed out; selection is rejected.
        public let isSuspended: Bool
        public let info: CameraInfo?

        public var position: AVCaptureDevice.Position {
            AVCaptureDevice.Position(rawValue: positionRaw) ?? .unspecified
        }

        public init(uniqueID: String, localizedName: String,
                    positionRaw: Int, isActive: Bool,
                    isSuspended: Bool = false, info: CameraInfo?) {
            self.uniqueID = uniqueID
            self.localizedName = localizedName
            self.positionRaw = positionRaw
            self.isActive = isActive
            self.isSuspended = isSuspended
            self.info = info
        }
    }

    // MARK: - Camera capabilities + state (THE control-plane answer)

    /// What the camera HAS and what it is DOING, as one value. Answers every
    /// control command (`inReplyTo` echoes it; `error` says why it was
    /// refused, with the state still the unchanged truth), and is pushed
    /// under `.requestcapabilities` on link-up and whenever the camera
    /// changes something on its own. Remotes keep the latest one per camera
    /// and derive every control from it. See Docs/control-plane.md.
    public class CameraCapabilitiesResp: Message, @unchecked Sendable {
        public let frontCamera: CameraInfo?
        public let backCamera: CameraInfo?
        public let currentCamera: AVCaptureDevice.Position
        public let currentLens: CameraLensType
        public let currentZoom: CGFloat
        public let currentVideoResolution: VideoResolution
        public let currentVideoFrameRate: VideoFrameRate
        public let currentPhotoFormat: PhotoFormat
        public let currentHDRMode: HDRMode
        public let cameraDevices: [CameraDeviceEntry]
        public let activeDeviceID: String?
        /// True when this peer's build understands `RemoteCmd.FocusAtPoint`. The
        /// monitor's tap-to-focus gate reads this so it never sends the command
        /// to a peer that would decode it as `TakePicture`.
        public let supportsFocusPoint: Bool
        /// True when this peer's build understands
        /// `RemoteCmd.SetCameraPreviewMode`. The monitor's standby gate reads
        /// this so it never sends the command to a peer that would misread it.
        public let supportsPreviewMode: Bool
        /// True when this peer's build can join a multicam director session
        /// (scheduled capture, stream profiles). A director must not send
        /// multicam commands to a peer that doesn't advertise this.
        public let supportsMulticam: Bool
        /// The camera's current local-preview mode, so the monitor can reflect
        /// it from the first capabilities exchange.
        public let previewMode: CameraPreviewMode
        public let torchOn: Bool
        public let flashMode: AVCaptureDevice.FlashMode
        public let aspectRatio: AspectRatio
        /// The camera's exposure truth and ranges. Nil = this device offers
        /// neither EV bias nor manual exposure; the director shows no
        /// exposure controls and never sends `SetExposure`.
        public let exposure: ExposureState?
        /// The session configuration the camera is running (photo = full-sensor
        /// stills, video = the selected video format). Nil = peer predates
        /// mode pre-warming; the director never sends `SetCameraMode` to it
        /// (presence is the capability, as with `exposure`).
        public let cameraMode: RecordingMode?
        /// Portrait's settings on the ACTIVE camera. Presence is the
        /// capability: the camera can take Portrait stills (it delivers
        /// depth). The director offers Portrait only when every camera in the
        /// rig reports it, and sends `SetPortrait` only to one that does.
        public let portrait: PortraitState?
        /// Both cameras at once. Presence is the capability: this device can
        /// run its back and front cameras together, and this is the lane that
        /// takes `SetDualCamera`. Composed by the rig, which owns the switch.
        public var dualCamera: DualCameraState?
        /// The control command this answers; `.requestcapabilities` for an
        /// unsolicited push. Set by the camera coordinator before sending.
        public var inReplyTo: RemoteShutter_CommandAction
        /// Why the command was refused (nil = applied).
        public var error: Error?

        public init(frontCamera: CameraInfo?, backCamera: CameraInfo?,
                   currentCamera: AVCaptureDevice.Position, currentLens: CameraLensType,
                   currentZoom: CGFloat,
                   currentVideoResolution: VideoResolution = .hd1080p,
                   currentVideoFrameRate: VideoFrameRate = .fps30,
                   currentPhotoFormat: PhotoFormat = .jpeg,
                   currentHDRMode: HDRMode = .off,
                   cameraDevices: [CameraDeviceEntry] = [],
                   activeDeviceID: String? = nil,
                   supportsFocusPoint: Bool = false,
                   supportsPreviewMode: Bool = false,
                   supportsMulticam: Bool = false,
                   previewMode: CameraPreviewMode = .on,
                   torchOn: Bool = false,
                   flashMode: AVCaptureDevice.FlashMode = .off,
                   aspectRatio: AspectRatio = .sixteenNine,
                   exposure: ExposureState? = nil,
                   cameraMode: RecordingMode? = nil,
                   portrait: PortraitState? = nil,
                   dualCamera: DualCameraState? = nil,
                   inReplyTo: RemoteShutter_CommandAction = .requestcapabilities,
                   error: Error?) {
            self.frontCamera = frontCamera
            self.backCamera = backCamera
            self.currentCamera = currentCamera
            self.currentLens = currentLens
            self.currentZoom = currentZoom
            self.currentVideoResolution = currentVideoResolution
            self.currentVideoFrameRate = currentVideoFrameRate
            self.currentPhotoFormat = currentPhotoFormat
            self.currentHDRMode = currentHDRMode
            self.cameraDevices = cameraDevices
            self.activeDeviceID = activeDeviceID
            self.supportsFocusPoint = supportsFocusPoint
            self.supportsPreviewMode = supportsPreviewMode
            self.supportsMulticam = supportsMulticam
            self.previewMode = previewMode
            self.torchOn = torchOn
            self.flashMode = flashMode
            self.aspectRatio = aspectRatio
            self.exposure = exposure
            self.cameraMode = cameraMode
            self.portrait = portrait
            self.dualCamera = dualCamera
            self.inReplyTo = inReplyTo
            self.error = error
            super.init(sender: nil)
        }

        public func getCurrentCameraInfo() -> CameraInfo? {
            return currentCamera == .front ? frontCamera : backCamera
        }
    }

    // MARK: - Camera state report (v10)

    /// THE recording-truth channel: a snapshot of the camera's recording
    /// state, produced by exactly one site (the camera coordinator's
    /// `sendCameraStateReport`), pushed on every recording state change and
    /// on link-up, and re-pushed with every capabilities answer. `seq` is
    /// monotonic per camera session; receivers drop anything older than the
    /// last report absorbed, so a re-push can never fight a live push.
    /// Capabilities describe hardware; THIS message says what the camera is
    /// doing.
    public class CameraStateReport: Message, @unchecked Sendable {
        /// EXPLICIT recording state — never inferred from a sentinel
        /// timestamp. While recording, the CAMERA drives the remote's timer:
        /// it sends elapsed-ms ticks and the remote displays exactly the last
        /// value received. No clocks are ever compared across devices.
        public enum RecordingState: Equatable {
            case idle
            case recording(elapsedMillis: UInt64)
        }

        public let seq: UInt64
        public let state: RecordingState

        public init(seq: UInt64, state: RecordingState) {
            self.seq = seq
            self.state = state
            super.init(sender: nil)
        }
    }

    // MARK: - Lens Switching Remote Commands

    public class SwitchLens: Message, @unchecked Sendable {
        public let lensType: CameraLensType

        public init(lensType: CameraLensType) {
            self.lensType = lensType
            super.init(sender: nil)
        }
    }


    /// What the two role announcements have in common: who the peer says it is.
    /// `shortVersion` is the pairing gate (see `PeerAppCompatibility`); the other
    /// two are diagnostics, carried so a refusal in the field can be read back
    /// from a log rather than guessed at.
    public protocol RoleAnnouncement {
        var bundleVersion: Int { get }
        var shortVersion: String { get }
        var platform: String { get }
    }

    public class PeerBecameCamera: Message, RoleAnnouncement, @unchecked Sendable {
        public let bundleVersion: Int, shortVersion: String, platform: String

        class func createWithDefaults() -> PeerBecameCamera {
            let (bundleVersion, shortVersion, platform) = getDeviceInfo()
            return PeerBecameCamera(bundleVersion: bundleVersion, shortVersion: shortVersion, platform: platform)
        }

        public init(bundleVersion: Int, shortVersion: String, platform: String) {
            self.bundleVersion = bundleVersion
            self.shortVersion = shortVersion
            self.platform = platform
            super.init(sender: nil)
        }
    }

    public class PeerBecameMonitor: Message, RoleAnnouncement, @unchecked Sendable {
        public let bundleVersion: Int, shortVersion: String, platform: String

        class func createWithDefaults() -> PeerBecameMonitor {
            let (bundleVersion, shortVersion, platform) = getDeviceInfo()
            return PeerBecameMonitor(bundleVersion: bundleVersion, shortVersion: shortVersion, platform: platform)
        }

        public init(bundleVersion: Int, shortVersion: String, platform: String) {
            self.bundleVersion = bundleVersion
            self.shortVersion = shortVersion
            self.platform = platform
            super.init(sender: nil)
        }
    }

    public class ToggleFlash: Message, @unchecked Sendable {
        public init() {
            super.init(sender: nil)
        }
    }


    // MARK: - Torch Commands for Video Recording

    public class ToggleTorch: Message, @unchecked Sendable {
        public init() {
            super.init(sender: nil)
        }
    }


    public class ToggleCamera: Message, @unchecked Sendable {
        public init() {
            super.init(sender: nil)
        }
    }


    // MARK: - Camera Device Selection (guarded by capability advertising)

    /// Switch the camera peer to the device with this uniqueID. Only valid
    /// against peers whose capabilities carried a non-empty `cameraDevices`
    /// list.
    public class SelectCameraDevice: Message, @unchecked Sendable {
        public let uniqueID: String

        public init(uniqueID: String) {
            self.uniqueID = uniqueID
            super.init(sender: nil)
        }
    }



    public class RequestCameraCapabilities: Message, @unchecked Sendable {
        public init() {
            super.init(sender: nil)
        }
    }

    // MARK: - Video Quality Commands

    public class SetVideoQuality: Message, @unchecked Sendable {
        public let resolution: VideoResolution
        public let frameRate: VideoFrameRate

        public init(resolution: VideoResolution, frameRate: VideoFrameRate) {
            self.resolution = resolution
            self.frameRate = frameRate
            super.init(sender: nil)
        }
    }


    // MARK: - Photo Quality Commands

    public class SetPhotoQuality: Message, @unchecked Sendable {
        public let format: PhotoFormat
        public let hdrMode: HDRMode

        public init(format: PhotoFormat, hdrMode: HDRMode) {
            self.format = format
            self.hdrMode = hdrMode
            super.init(sender: nil)
        }
    }


    // MARK: - Timer Countdown Command

    public class TimerCountdown: Message, @unchecked Sendable {
        public let value: Int

        public init(value: Int) {
            self.value = value
            super.init(sender: nil)
        }
    }

    // MARK: - Capture Mode Command

    /// Pre-warms the camera's photo/video session configuration when the
    /// director's mode toggle flips, so the sensor reconfigure is paid at the
    /// toggle, not at the shutter. A setting push, never the trigger: capture
    /// commands still set the mode at arrival.
    public class SetCameraMode: Message, @unchecked Sendable {
        public let mode: RecordingMode

        public init(mode: RecordingMode) {
            self.mode = mode
            super.init(sender: nil)
        }
    }

    // MARK: - Portrait Command

    /// Director -> camera: Portrait's rig setting, the f-number of the blur.
    /// The camera clamps it into the range it reports and answers, like every
    /// control command, with its full state. Only sent to a camera whose
    /// state carries a `portrait` block.
    public class SetPortrait: Message, @unchecked Sendable {
        public let aperture: Float

        public init(aperture: Float) {
            self.aperture = aperture
            super.init(sender: nil)
        }
    }

    // MARK: - Dual Camera Command

    /// Director -> camera: shoot with the back and the front camera at once,
    /// or go back to one. Answered, like every control command, with the
    /// camera's full state. Only sent to a camera whose state carries a
    /// `dualCamera` block. The second camera then joins the rig by itself, as
    /// lane 1 of the same connection (`LaneTransport.swift`).
    public class SetDualCamera: Message, @unchecked Sendable {
        public let enabled: Bool

        public init(enabled: Bool) {
            self.enabled = enabled
            super.init(sender: nil)
        }
    }

    /// A message that belongs to one of the sender's cameras other than the
    /// device itself. Only the transport sees it: `LaneMux` wraps on the way
    /// out and unwraps on the way in, so no session code handles a lane.
    public class OnLane: Message, @unchecked Sendable {
        public let lane: UInt8
        public let message: Message

        public init(lane: UInt8, message: Message) {
            self.lane = lane
            self.message = message
            super.init(sender: nil)
        }
    }

    // MARK: - Aspect Ratio Commands

    public class SetAspectRatio: Message, @unchecked Sendable {
        public let aspectRatio: AspectRatio

        public init(aspectRatio: AspectRatio) {
            self.aspectRatio = aspectRatio
            super.init(sender: nil)
        }
    }

}

extension RemoteShutter_RefusalReason {
    /// This device's wording of a fixed refusal cause; nil for `.unknown`.
    var localizedMessage: String? {
        switch self {
        case .microphonedenied:
            return NSLocalizedString("microphone_off_on_camera",
                                     comment: "A camera refused to record: its microphone access is off")
        case .unknown:
            return nil
        }
    }
}

/// Portrait's settings, as the camera reports them in every state reply: the
/// f-number applied to the blur and the range this camera accepts. Presence
/// is the capability (carried exactly when the active camera can take
/// Portrait stills). A Portrait still is the capture file itself, with depth
/// and mattes embedded and no blur in the pixels, so Photos draws the blur
/// and offers its own depth control.
public struct PortraitState: Equatable, Sendable {
    public var aperture: Float
    public var minAperture: Float
    public var maxAperture: Float

    public init(aperture: Float, minAperture: Float, maxAperture: Float) {
        self.aperture = aperture
        self.minAperture = minAperture
        self.maxAperture = maxAperture
    }
}

/// Whether the camera is shooting with its back and front cameras at once,
/// as it reports in every state reply. Presence is the capability.
public struct DualCameraState: Equatable, Sendable {
    public var enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }
}

/// A command that names one instant twice: on the director's clock and on the
/// receiving camera's. The difference is the director's estimate of how far
/// apart the two clocks are, fresh with every command, so a camera never has
/// to remember one.
protocol ClockedCommand {
    var fireAtCameraClockMillis: UInt64 { get }
    var anchorMillis: UInt64 { get }
}

extension ClockedCommand {
    /// Camera clock − director clock, in ms, as the director measured it.
    var clockOffsetMillis: Int64 {
        Int64(clamping: fireAtCameraClockMillis) - Int64(clamping: anchorMillis)
    }
}

extension RemoteCmd.ScheduledCapture: ClockedCommand {}
extension RemoteCmd.ScheduledStartRecording: ClockedCommand {}
extension RemoteCmd.ScheduledStopRecording: ClockedCommand {}
