//
//  ClockOffsetEstimator.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import CoreMedia
import Foundation

/// The millisecond clock both ends of a clock-sync exchange read. Monotonic
/// while the app runs (never jumps with NTP/wall-clock changes), but it
/// pauses in deep sleep and restarts per boot — which is why offsets are
/// re-estimated on every foreground and never persisted.
enum SyncClock {
    static func nowMillis() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    /// `time`, read on `clock`, as this clock's milliseconds. A capture
    /// session stamps its frames on its own clock (the audio device's, when a
    /// microphone leads); this is the same instant on the clock the sync
    /// exchange uses. Nil `clock` means `time` is already host time.
    static func millis(of time: CMTime, on clock: CMClock?) -> UInt64 {
        let hostTime = clock.map { CMSyncConvertTime(time, from: $0, to: CMClockGetHostTimeClock()) } ?? time
        return UInt64(max(0, (hostTime.seconds * 1000).rounded()))
    }

    /// The camera's clock at the instant the director's clock reads
    /// `directorMillis`. `offsetMillis` is camera clock − director clock.
    static func cameraMillis(atDirector directorMillis: UInt64, offsetMillis: Int64) -> UInt64 {
        UInt64(max(0, Int64(clamping: directorMillis) + offsetMillis))
    }

    /// The director's clock at the instant the camera's clock reads
    /// `cameraMillis`: the director is the base clock every clip is pinned to.
    static func directorMillis(atCamera cameraMillis: UInt64, offsetMillis: Int64) -> UInt64 {
        UInt64(max(0, Int64(clamping: cameraMillis) - offsetMillis))
    }
}

/// One ping/pong exchange reduced to an offset estimate.
struct ClockOffsetSample: Equatable {
    /// camera clock − director clock, in ms. Adding this to a director
    /// timestamp yields the same instant on the camera's clock.
    let offsetMillis: Int64
    /// Round trip of the exchange; smaller = tighter estimate (the error
    /// bound is the RTT asymmetry, at most rtt/2).
    let roundTripMillis: Int64
}

/// NTP-style offset estimation over the session link: keep a short window of
/// exchanges and trust the minimum-RTT one — a queued or retransmitted
/// exchange has a large RTT and an unreliable midpoint, so it should never
/// outvote a clean one.
///
/// Pure value type: callers supply every timestamp, so tests need no clocks.
struct ClockOffsetEstimator {
    /// Twenty exchanges, two seconds apart, is forty seconds. Long enough that
    /// a congested link still gets one clean exchange in; short enough that a
    /// camera drifting a millisecond a minute has moved less than one.
    static let windowSize = 20

    private(set) var samples: [ClockOffsetSample] = []

    /// Record one exchange: director sent at `t0Millis`, camera stamped
    /// `cameraClockMillis` at receipt, director received the pong at
    /// `t3Millis` (all in each side's own `SyncClock`). Returns the sample,
    /// or nil for a nonsensical exchange (pong before ping — a stale reply
    /// from before a clock reset).
    @discardableResult
    mutating func recordExchange(t0Millis: UInt64,
                                 cameraClockMillis: UInt64,
                                 t3Millis: UInt64) -> ClockOffsetSample? {
        guard t3Millis >= t0Millis else { return nil }
        let rtt = Int64(t3Millis - t0Millis)
        let directorMidpoint = Int64(bitPattern: t0Millis) + rtt / 2
        let sample = ClockOffsetSample(
            offsetMillis: Int64(bitPattern: cameraClockMillis) - directorMidpoint,
            roundTripMillis: rtt)
        samples.append(sample)
        if samples.count > Self.windowSize {
            samples.removeFirst(samples.count - Self.windowSize)
        }
        return sample
    }

    /// The trusted estimate: the minimum-RTT sample in the window.
    var best: ClockOffsetSample? {
        samples.min { $0.roundTripMillis < $1.roundTripMillis }
    }

    /// Drop everything — called when the clocks may have moved under us
    /// (either side backgrounded, or the peer reconnected).
    mutating func reset() {
        samples.removeAll()
    }
}
