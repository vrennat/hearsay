import Foundation

/// Pure policy and state machine for detecting an active call while Hearsay is idle and deciding
/// when to show or dismiss the `"In a call — Record?"` prompt.
public enum IdleCallPolicy {
    public static let triggerHoldSeconds: Double = 2.5
    public static let callEndedDismissSeconds: Double = 5.0
    public static let rearmQuietSeconds: Double = 45.0

    /// Dictation, voice-assistant, and developer voice helpers that briefly open the mic without being a call.
    private static let excludedSubstrings: [String] = [
        "com.tannervass.hearsay",
        "com.apple.corespeech",
        "com.apple.siri",
        "com.apple.voicememos",
        "com.apple.accessibility",
        "superwhisper",
        "wispr",
        "macwhisper",
        "talon",
        "openai.codex",
    ]

    /// Known call apps and browsers (including Chromium / WebKit audio & GPU helper bundle IDs).
    private static let recognizedCallPrefixes: [(match: String, family: String, displayName: String)] = [
        ("us.zoom.", "zoom", "Zoom"),
        ("com.tinyspeck.slack", "slack", "Slack"),
        ("com.microsoft.teams", "teams", "Teams"),
        ("com.apple.facetime", "facetime", "FaceTime"),
        ("com.apple.avconference", "facetime", "FaceTime"),
        ("com.hnc.discord", "discord", "Discord"),
        ("cisco-systems.spark", "webex", "Webex"),
        ("com.cisco.webex", "webex", "Webex"),
        ("app.tuple.", "tuple", "Tuple"),
        ("co.around.", "around", "Around"),
        ("net.birdup.", "birdup", "Call"),
        ("net.whatsapp.", "whatsapp", "WhatsApp"),
        ("ru.keepcoder.telegram", "telegram", "Telegram"),
        ("org.whispersystems.signal", "signal", "Signal"),
        ("com.loom.", "loom", "Loom"),
        ("com.google.chrome", "chrome", "Chrome"),
        ("company.thebrowser.", "arc", "Arc"),
        ("com.apple.safari", "safari", "Safari"),
        ("com.apple.webkit", "safari", "Safari"),
        ("com.brave.browser", "brave", "Brave"),
        ("org.mozilla.firefox", "firefox", "Firefox"),
        ("com.microsoft.edgemac", "edge", "Edge"),
        ("app.zen-browser.", "zen", "Zen"),
        ("com.kagi.kagimacos", "orion", "Orion"),
    ]

    public struct ActiveProc: Sendable, Equatable {
        public let pid: Int32
        public let bundleID: String?
        public let hasInputDevice: Bool
        public let isRunningOutput: Bool

        public init(pid: Int32, bundleID: String?, hasInputDevice: Bool, isRunningOutput: Bool = false) {
            self.pid = pid
            self.bundleID = bundleID
            self.hasInputDevice = hasInputDevice
            self.isRunningOutput = isRunningOutput
        }
    }

    public struct Classification: Sendable, Equatable {
        public let family: String
        public let defaultAppName: String
    }

    /// Classifies a process running mic input as a call candidate, or `nil` if it should be ignored.
    public static func classify(_ proc: ActiveProc, ownPID: Int32) -> Classification? {
        guard proc.pid != ownPID, proc.hasInputDevice else { return nil }
        let lower = (proc.bundleID ?? "").lowercased()
        if !lower.isEmpty {
            if excludedSubstrings.contains(where: { lower.contains($0) }) {
                return nil
            }
            for entry in recognizedCallPrefixes where lower.contains(entry.match) {
                return Classification(family: entry.family, defaultAppName: entry.displayName)
            }
        }
        // Fallback for unrecognized VoIP apps that simultaneously run both mic input and speaker output.
        if proc.isRunningOutput, !lower.isEmpty {
            return Classification(family: lower, defaultAppName: "Call")
        }
        return nil
    }

    /// Strips browser/app chrome from an AX window title to recover a clean meeting title when available.
    public static func cleanCallWindowTitle(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        let suffixes = [
            " - Google Chrome", " – Google Chrome", " — Google Chrome",
            " - Arc", " – Arc", " — Arc",
            " - Safari", " – Safari", " — Safari",
            " - Brave", " – Brave", " — Brave",
            " - Mozilla Firefox", " – Mozilla Firefox", " — Mozilla Firefox",
            " - Microsoft Edge", " – Microsoft Edge", " — Microsoft Edge",
            " - Slack", " – Slack", " — Slack",
            " | Microsoft Teams", " - Microsoft Teams",
        ]
        for suffix in suffixes where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Google Meet tab titles: "Meet - abc-defg-hij" or "Meet – Weekly Product Sync"
        for prefix in ["Meet - ", "Meet – ", "Meet — "] where s.hasPrefix(prefix) {
            let rest = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.looksLikeMeetCode(rest) { return "Google Meet" }
            if !rest.isEmpty { return rest }
        }

        let genericIgnore: Set<String> = [
            "zoom", "zoom workplace", "zoom.us", "new tab", "untitled", "window", "panel", ""
        ]
        if genericIgnore.contains(s.lowercased()) { return nil }
        if s.count > 90 { s = String(s.prefix(90)).trimmingCharacters(in: .whitespacesAndNewlines) }
        return s.isEmpty ? nil : s
    }

    private static func looksLikeMeetCode(_ s: String) -> Bool {
        let parts = s.split(separator: "-")
        return parts.count == 3 && parts.allSatisfy { $0.count >= 2 && $0.count <= 5 && $0.allSatisfy(\.isLetter) }
    }
}

/// Stateful poll tracker for `IdleCallDetector`, pure so prompt timing, snooze, and auto-dismiss are unit-tested.
public struct IdleCallTracker: Sendable {
    public enum Action: Sendable, Equatable {
        case none
        case prompt(family: String, appName: String, pid: Int32)
        case dismiss
    }

    private let ownPID: Int32
    private var activeSinceByFamily: [String: (since: Double, appName: String, pid: Int32)] = [:]
    private var promptedFamily: String?
    private var snoozedFamilies: Set<String> = []
    private var quietSince: Double?

    public init(ownPID: Int32) {
        self.ownPID = ownPID
    }

    public var isPromptShowing: Bool { promptedFamily != nil }

    /// Snoozes all currently active call families (used when the user clicks "Not now" or stops a recording
    /// while still connected to the call). Clears once all calls have been quiet for `rearmQuietSeconds`.
    public mutating func snoozeActive(now: Double) {
        for family in activeSinceByFamily.keys {
            snoozedFamilies.insert(family)
        }
        if let promptedFamily {
            snoozedFamilies.insert(promptedFamily)
        }
        promptedFamily = nil
        quietSince = nil
    }

    public mutating func clearPrompt() {
        promptedFamily = nil
    }

    public mutating func poll(_ procs: [IdleCallPolicy.ActiveProc], now: Double) -> Action {
        var currentFamilies: [String: (appName: String, pid: Int32)] = [:]
        for p in procs {
            if let c = IdleCallPolicy.classify(p, ownPID: ownPID), currentFamilies[c.family] == nil {
                currentFamilies[c.family] = (c.defaultAppName, p.pid)
            }
        }

        if currentFamilies.isEmpty {
            activeSinceByFamily.removeAll()
            if quietSince == nil { quietSince = now }
            if let q = quietSince, now - q >= IdleCallPolicy.rearmQuietSeconds {
                snoozedFamilies.removeAll()
            }
            if promptedFamily != nil, let q = quietSince, now - q >= IdleCallPolicy.callEndedDismissSeconds {
                promptedFamily = nil
                return .dismiss
            }
            return .none
        }

        quietSince = nil
        activeSinceByFamily = activeSinceByFamily.filter { currentFamilies[$0.key] != nil }
        for (family, info) in currentFamilies {
            if activeSinceByFamily[family] == nil {
                activeSinceByFamily[family] = (now, info.appName, info.pid)
            }
        }

        if promptedFamily != nil {
            return .none
        }

        for (family, entry) in activeSinceByFamily.sorted(by: { $0.value.since < $1.value.since }) {
            guard !snoozedFamilies.contains(family) else { continue }
            if now - entry.since >= IdleCallPolicy.triggerHoldSeconds {
                promptedFamily = family
                return .prompt(family: family, appName: entry.appName, pid: entry.pid)
            }
        }
        return .none
    }
}
