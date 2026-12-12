//
//  LaneTransport.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Combine
import Foundation
import MPCCompat
import Stormo

/**
 A phone shooting with both cameras is two cameras on one connection. Each
 camera is a lane: lane 0 is the device, lane 1 its second camera. A lane is
 a whole camera to the rest of the app (handshake, clock sync, preview,
 shots, files), which is what keeps the director and the camera state machine
 free of any notion of "the other camera".

 The trick is the peer. A lane gets a peer id of its own, derived from the
 device's, so everything keyed by peer (the director's lanes, the camera's
 session) works on it unchanged. Only `LaneMux`, here, knows that two peers
 share a connection: it stamps the lane on the envelope going out
 (`RemoteCmd.OnLane`) and reads it coming in.
 */
enum LanePeer {
    /// Follows the device's key in a lane's key. A real key is a 34-byte
    /// multihash and never ends this way.
    private static let marker = Array("~lane".utf8)

    /// The peer that stands for `lane` of `device`. Lane 0 is the device.
    static func peer(_ device: MCPeerID, lane: UInt8) -> MCPeerID {
        guard lane != 0 else { return device }
        return MCPeerID(keyHash: device.keyHash + marker + [lane],
                        displayName: name(device.displayName, lane: lane))
    }

    /// The device a peer lives on and its lane there: the inverse of `peer`.
    static func split(_ peer: MCPeerID) -> (device: MCPeerID, lane: UInt8) {
        let key = peer.keyHash
        let tail = marker.count + 1
        guard key.count > tail, let lane = key.last, lane != 0,
              key.dropLast().suffix(marker.count).elementsEqual(marker) else { return (peer, 0) }
        return (MCPeerID(keyHash: Data(key.dropLast(tail)), displayName: peer.displayName), lane)
    }

    /// What the director calls a device's second camera, and so what its
    /// files are named after. The device's name is cut to leave room, so the
    /// two cameras never end up with the same file-name field.
    static func name(_ deviceName: String, lane: UInt8) -> String {
        guard lane != 0 else { return deviceName }
        let label = lane == 1
            ? NSLocalizedString("Front", comment: "name of a phone's front camera when it shoots with both")
            : "\(lane + 1)"
        let room = max(0, DeviceNamePreference.maxLength - label.count - 1)
        return "\(deviceName.prefix(room)) \(label)"
    }

    /// The name a lane's file travels under: resources carry no envelope, so
    /// the lane rides in front of the name.
    static func resourceName(_ name: String, lane: UInt8) -> String {
        lane == 0 ? name : "lane\(lane)~\(name)"
    }

    /// The inverse of `resourceName`.
    static func splitResourceName(_ wireName: String) -> (name: String, lane: UInt8) {
        guard wireName.hasPrefix("lane"), let tilde = wireName.firstIndex(of: "~"),
              let lane = UInt8(wireName[wireName.index(wireName.startIndex, offsetBy: 4)..<tilde]),
              lane != 0 else { return (wireName, 0) }
        return (String(wireName[wireName.index(after: tilde)...]), lane)
    }
}

/**
 Wraps the transport and carries every lane over it. Both roles use the same
 one, composed where the transport is made.

 Going out, a message to a lane's peer is sent to the device with the lane on
 its envelope. Coming in:

 - On the camera, a lane this device opened (`openLane`) gets its traffic at
   its own `LaneEndpoint`. Every time a director greets the device
   (`PeerBecameMonitor` on lane 0: a reconnect, or the director screen
   opening again) the lane is told a peer connected, which makes its camera
   announce itself. It goes down with the connection.
 - On the director, a lane appears when a camera announces itself on it
   (`PeerBecameCamera`): the delegate is told a peer connected, then gets the
   lane's messages from that peer. It disconnects with the device.
 */
final class LaneMux: MultipeerServiceProtocol, MultipeerServiceDelegate, @unchecked Sendable {

    private let inner: any MultipeerServiceProtocol
    weak var delegate: MultipeerServiceDelegate?

    private struct Lanes {
        /// Camera side: the lanes this device opened.
        var local: [UInt8: WeakEndpoint] = [:]
        /// Director side: the lanes each connected device has announced.
        var remote: [MCPeerID: Set<UInt8>] = [:]
    }
    private struct WeakEndpoint { weak var endpoint: LaneEndpoint? }
    private let lanes = Locked(Lanes())

    init(_ inner: any MultipeerServiceProtocol) {
        self.inner = inner
        inner.delegate = self
    }

    // MARK: Camera side

    /// Opens `lane` on this device and returns the transport its camera
    /// talks through. Its peers are the device's, so a lane opened while a
    /// director is connected (the one that asked for it) can talk at once.
    func openLane(_ lane: UInt8) -> (any MultipeerServiceProtocol)? {
        guard lane != 0 else { return nil }
        let endpoint = LaneEndpoint(mux: self, lane: lane)
        lanes.mutate { $0.local[lane] = WeakEndpoint(endpoint: endpoint) }
        return endpoint
    }

    func closeLane(_ lane: UInt8) {
        lanes.mutate { $0.local[lane] = nil }
    }

    private func localEndpoint(_ lane: UInt8) -> LaneEndpoint? {
        lanes.value.local[lane]?.endpoint
    }

    // MARK: MultipeerServiceProtocol

    var session: MCSession! { inner.session }
    var connectedPeers: [MCPeerID] { inner.connectedPeers }
    var progressCancellables: Set<AnyCancellable> {
        get { inner.progressCancellables }
        set { inner.progressCancellables = newValue }
    }

    func startAdvertisingOnly(discoveryInfo: [String: String]?) {
        inner.startAdvertisingOnly(discoveryInfo: discoveryInfo)
    }
    func startBrowsingOnly() { inner.startBrowsingOnly() }
    func stopAdvertisingAndBrowsing() { inner.stopAdvertisingAndBrowsing() }
    func disconnect() { inner.disconnect() }
    func stopSession() { inner.stopSession() }

    /// A lane has no radio of its own: its device is the one to invite.
    func invitePeer(_ peer: MCPeerID, timeout: TimeInterval) {
        guard LanePeer.split(peer).lane == 0 else { return }
        inner.invitePeer(peer, timeout: timeout)
    }

    @discardableResult
    func send(_ msg: Message, to peers: [MCPeerID], mode: MCSessionSendDataMode) -> Bool {
        guard !peers.isEmpty else { return inner.send(msg, to: peers, mode: mode) }
        var devices: [UInt8: [MCPeerID]] = [:]
        for peer in peers {
            let (device, lane) = LanePeer.split(peer)
            devices[lane, default: []].append(device)
        }
        var sent = true
        for (lane, devices) in devices {
            let outbound = lane == 0 ? msg : RemoteCmd.OnLane(lane: lane, message: msg)
            sent = inner.send(outbound, to: devices, mode: mode) && sent
        }
        return sent
    }

    func sendResource(at url: URL, withName name: String, toPeer peer: MCPeerID,
                      completion: @escaping (Error?) -> Void) -> Progress? {
        let (device, lane) = LanePeer.split(peer)
        return inner.sendResource(at: url, withName: LanePeer.resourceName(name, lane: lane),
                                  toPeer: device, completion: completion)
    }

    // MARK: MultipeerServiceDelegate (from the wrapped transport)

    func didReceiveMessage(_ message: Message, from peer: MCPeerID) {
        guard let onLane = message as? RemoteCmd.OnLane else {
            delegate?.didReceiveMessage(message, from: peer)
            // A director greeted this device: its other cameras announce
            // themselves to it, whether or not they did to the last one.
            if message is RemoteCmd.PeerBecameMonitor { raiseLocalLanes(to: peer) }
            return
        }
        let lanePeer = LanePeer.peer(peer, lane: onLane.lane)
        if let endpoint = localEndpoint(onLane.lane) {
            Self.deliver(onLane.message, from: lanePeer, to: endpoint.delegate)
            return
        }
        switch onLane.message {
        case is RemoteCmd.PeerBecameCamera:
            // The announcement is the connection: every (re)announce is a
            // fresh session on that lane, exactly as a device reconnecting.
            lanes.mutate { $0.remote[peer, default: []].insert(onLane.lane) }
            delegate?.peerDidConnect(lanePeer)
        case is RemoteCmd.EndSession:
            lanes.mutate { _ = $0.remote[peer]?.remove(onLane.lane) }
        default:
            guard lanes.value.remote[peer]?.contains(onLane.lane) == true else {
                logWarning("lane \(onLane.lane) of \(peer.displayName) is not open: " +
                           "dropped \(type(of: onLane.message))")
                return
            }
        }
        Self.deliver(onLane.message, from: lanePeer, to: delegate)
    }

    /// The transport's own routing (`MultipeerService`), for a lane's message.
    private static func deliver(_ message: Message, from peer: MCPeerID, to delegate: MultipeerServiceDelegate?) {
        switch message {
        case let request as RemoteCmd.RequestFrame:
            delegate?.didReceiveFrameRequest(request)
        case let frame as RemoteCmd.SendFrame:
            delegate?.didReceiveFrame(frame, from: peer)
        default:
            delegate?.didReceiveMessage(message, from: peer)
        }
    }

    private func raiseLocalLanes(to device: MCPeerID) {
        let raised = lanes.value.local.compactMap { lane, box in box.endpoint.map { (lane, $0) } }
        for (lane, endpoint) in raised.sorted(by: { $0.0 < $1.0 }) {
            endpoint.delegate?.peerDidConnect(LanePeer.peer(device, lane: lane))
        }
    }

    func didReceiveFrameRequest(_ request: RemoteCmd.RequestFrame) {
        delegate?.didReceiveFrameRequest(request)
    }

    func didReceiveFrame(_ frame: RemoteCmd.SendFrame, from peer: MCPeerID) {
        delegate?.didReceiveFrame(frame, from: peer)
    }

    func peerDidConnect(_ peer: MCPeerID) {
        // Local lanes wait for the director's greeting.
        delegate?.peerDidConnect(peer)
    }

    func peerDidDisconnect(_ peer: MCPeerID) {
        var local: [(UInt8, LaneEndpoint)] = []
        var remote: Set<UInt8> = []
        lanes.mutate { lanes in
            local = lanes.local.compactMap { lane, box in box.endpoint.map { (lane, $0) } }
            remote = lanes.remote.removeValue(forKey: peer) ?? []
        }
        for (lane, endpoint) in local {
            endpoint.delegate?.peerDidDisconnect(LanePeer.peer(peer, lane: lane))
        }
        for lane in remote.sorted() {
            delegate?.peerDidDisconnect(LanePeer.peer(peer, lane: lane))
        }
        delegate?.peerDidDisconnect(peer)
    }

    func didDetectIncompatibility() { delegate?.didDetectIncompatibility() }

    func didStartReceivingResource(name: String, from peer: MCPeerID, progress: Progress) {
        let (name, lane) = LanePeer.splitResourceName(name)
        (localEndpoint(lane)?.delegate ?? delegate)?
            .didStartReceivingResource(name: name, from: LanePeer.peer(peer, lane: lane), progress: progress)
    }

    func didFinishReceivingResource(name: String, from peer: MCPeerID, at localURL: URL?, error: Error?) {
        let (name, lane) = LanePeer.splitResourceName(name)
        (localEndpoint(lane)?.delegate ?? delegate)?
            .didFinishReceivingResource(name: name, from: LanePeer.peer(peer, lane: lane), at: localURL, error: error)
    }

    func browserDidFindPeer(_ peer: MCPeerID) { delegate?.browserDidFindPeer(peer) }
    func browserDidLosePeer(_ peer: MCPeerID) { delegate?.browserDidLosePeer(peer) }
    func browserDidFail(_ error: Error) { delegate?.browserDidFail(error) }
    func advertiserDidFail(_ error: Error) { delegate?.advertiserDidFail(error) }
}

/**
 The transport a camera's second lane talks through: the device's connection,
 seen from that lane. Its peers are the device's peers on this lane, and its
 sends go out stamped. It owns no radio and no connection, so everything that
 would touch one does nothing here: the device's own session decides when the
 connection lives and dies, and this lane follows.
 */
final class LaneEndpoint: MultipeerServiceProtocol, @unchecked Sendable {
    private let mux: LaneMux
    let lane: UInt8
    weak var delegate: MultipeerServiceDelegate?

    fileprivate init(mux: LaneMux, lane: UInt8) {
        self.mux = mux
        self.lane = lane
    }

    var session: MCSession! { mux.session }
    var connectedPeers: [MCPeerID] { mux.connectedPeers.map { LanePeer.peer($0, lane: lane) } }
    var progressCancellables: Set<AnyCancellable> {
        get { mux.progressCancellables }
        set { mux.progressCancellables = newValue }
    }

    func startAdvertisingOnly(discoveryInfo: [String: String]?) {}
    func startBrowsingOnly() {}
    func stopAdvertisingAndBrowsing() {}
    func disconnect() {}
    func stopSession() {}
    func invitePeer(_ peer: MCPeerID, timeout: TimeInterval) {}

    @discardableResult
    func send(_ msg: Message, to peers: [MCPeerID], mode: MCSessionSendDataMode) -> Bool {
        mux.send(msg, to: peers, mode: mode)
    }

    func sendResource(at url: URL, withName name: String, toPeer peer: MCPeerID,
                      completion: @escaping (Error?) -> Void) -> Progress? {
        mux.sendResource(at: url, withName: name, toPeer: peer, completion: completion)
    }
}
