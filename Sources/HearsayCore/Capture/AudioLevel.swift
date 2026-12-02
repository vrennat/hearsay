import Foundation

/// Per-stream level the capture exposes: current dBFS, last buffer time and last "heard" (loud) buffer
/// time, which end detection reads. Times are host seconds (`HostClock`).
public struct AudioLevel: Sendable, Equatable {
    /// "Heard": call apps play silence for the whole call, a quiet headset mic sat near -63 dBFS,
    /// office talk ran about -47.
    public static let loudThreshold: Float = -46
    public static let floor: Float = -100

    public private(set) var dBFS: Float = AudioLevel.floor
    public private(set) var lastBufferAt: Double?
    public private(set) var lastLoudAt: Double?

    public init() {}

    public mutating func record(dBFS level: Float, at time: Double) {
        dBFS = level
        lastBufferAt = time
        if level > Self.loudThreshold { lastLoudAt = time }
    }

    /// How long "hearing" / "playing" holds after the last qualifying buffer, so the menu's state word
    /// does not flip between words and pauses (buffers arrive in bursts; a 0.3 s gap read as quiet).
    public static let activeHold: Double = 1.5

    /// A loud buffer within `activeHold`: the mic is picking up sound, not just delivering silence.
    public func isHearing(now: Double) -> Bool {
        guard let t = lastLoudAt else { return false }
        return now - t < Self.activeHold
    }

    /// Any buffer within `activeHold`: for the call tap, which delivers nothing while no app plays.
    public func isFlowing(now: Double) -> Bool {
        guard let t = lastBufferAt else { return false }
        return now - t < Self.activeHold
    }

    /// Reads the floor once buffers stop for 0.3 s.
    public func displayLevel(now: Double) -> Float {
        guard let last = lastBufferAt, now - last < 0.3 else { return Self.floor }
        return dBFS
    }

    /// RMS over the channels that carry signal (`ChannelFold`), in dBFS. Averaging dead interface
    /// inputs in read a 4-input device 6 dB low and tripped the "no microphone audio" warning.
    public static func dBFS(channels: [UnsafePointer<Float>], frames: Int) -> Float {
        ChannelFold.dBFS(channels, frames: frames, floor: floor)
    }
}

/// Smoothed microphone dBFS readout for the recording pill, tuned so syllable-rate RMS swings stay
/// readable (~4 Hz display cadence with fast attack, smooth release, and a short inter-word hold).
public struct DecibelReadout: Sendable, Equatable {
    public enum Zone: Sendable, Equatable {
        case silent   // < -52 dBFS (after hold expires)
        case quiet    // -52 ..< -28 dBFS
        case ideal    // -28 ... -9 dBFS
        case warm     // -9 ..< -5 dBFS
        case hot      // >= -5 dBFS
    }

    public static let silenceGate: Float = -52
    public static let holdDuration: Double = 1.0
    public static let displayInterval: Double = 0.25

    public private(set) var smoothedDB: Float = AudioLevel.floor
    public private(set) var displayedDB: Int?
    public private(set) var zone: Zone = .silent

    private var lastStepAt: Double?
    private var lastActiveAt: Double?
    private var lastDisplayAt: Double?

    public init() {}

    public mutating func reset() {
        smoothedDB = AudioLevel.floor
        displayedDB = nil
        zone = .silent
        lastStepAt = nil
        lastActiveAt = nil
        lastDisplayAt = nil
    }

    public mutating func step(rawDB: Float, at now: Double) {
        let dt = lastStepAt.map { min(0.25, max(0, now - $0)) } ?? (1.0 / 60.0)
        lastStepAt = now

        if rawDB <= AudioLevel.floor + 1 {
            // Stream stopped or muted: clear immediately rather than holding stale numbers.
            if let active = lastActiveAt, now - active >= 0.35 {
                reset()
                lastStepAt = now
                return
            }
        }

        if rawDB >= Self.silenceGate {
            lastActiveAt = now
            if smoothedDB < Self.silenceGate {
                smoothedDB = rawDB
            } else {
                // Fast attack (~110 ms) so loud peaks register promptly; ~420 ms release for steady reading.
                let alpha = Float(1.0 - exp(-dt * (rawDB > smoothedDB ? 9.0 : 2.4)))
                smoothedDB += (rawDB - smoothedDB) * alpha
            }
        } else if let active = lastActiveAt, now - active < Self.holdDuration {
            let alpha = Float(1.0 - exp(-dt * 1.6))
            smoothedDB += (max(Self.silenceGate - 2, rawDB) - smoothedDB) * alpha
        } else {
            smoothedDB = AudioLevel.floor
            displayedDB = nil
            zone = .silent
            lastDisplayAt = nil
            return
        }

        let urgentPeak = smoothedDB >= -5 && zone != .hot
        if !urgentPeak, let lastDisp = lastDisplayAt, now - lastDisp < Self.displayInterval, displayedDB != nil {
            return
        }
        lastDisplayAt = now
        let rounded = max(-60, min(0, Int(smoothedDB.rounded())))
        displayedDB = rounded
        zone = Self.classify(Float(rounded))
    }

    public static func classify(_ db: Float) -> Zone {
        if db < silenceGate { return .silent }
        if db < -28 { return .quiet }
        if db <= -9 { return .ideal }
        if db < -5 { return .warm }
        return .hot
    }

    public var formatted: String {
        guard let db = displayedDB else { return "— dB" }
        return db == 0 ? "0 dB" : "−\(abs(db)) dB"
    }

    public var spokenDescription: String {
        guard let db = displayedDB else { return "Silent" }
        let status = switch zone {
        case .silent: "silent"
        case .quiet: "quiet"
        case .ideal: "normal"
        case .warm, .hot: "loud"
        }
        return "\(db) decibels, \(status)"
    }
}
