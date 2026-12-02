import AppKit
import ApplicationServices
import Foundation
import HearsayCore

/// Inspects active call / browser window titles via Accessibility (`AXIsProcessTrusted()`) to supply
/// a human-readable call name for the idle `"In a call — Record?"` prompt and a fallback meeting title
/// when no Calendar event matches an ad-hoc call or huddle.
@MainActor
enum AXCallContext {
    private static let hostBundleMap: [(helperPrefix: String, hostBundleID: String)] = [
        ("com.google.chrome", "com.google.Chrome"),
        ("company.thebrowser.browser", "company.thebrowser.Browser"),
        ("com.apple.webkit", "com.apple.Safari"),
        ("com.brave.browser", "com.brave.Browser"),
        ("org.mozilla.firefox", "org.mozilla.firefox"),
        ("com.microsoft.edgemac", "com.microsoft.edgemac"),
        ("com.tinyspeck.slack", "com.tinyspeck.slackmacgap"),
        ("us.zoom.", "us.zoom.xos"),
        ("com.microsoft.teams", "com.microsoft.teams2"),
    ]

    /// Best human-readable label for a detected call process (e.g. `"Weekly Sync"` or `"Zoom"`).
    static func describeCall(pid: pid_t, bundleID: String?, fallbackAppName: String) -> (appName: String, meetingTitle: String?) {
        let hostApp = resolveHostApplication(pid: pid, bundleID: bundleID)
        let appName = hostApp?.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApp = (appName?.isEmpty == false ? appName! : fallbackAppName)

        guard AXIsProcessTrusted(), let targetPID = hostApp?.processIdentifier ?? (pid > 0 ? pid : nil) else {
            return (cleanApp, nil)
        }
        let titles = windowTitles(for: targetPID)
        for raw in titles {
            if let cleaned = IdleCallPolicy.cleanCallWindowTitle(raw) {
                // Prefer call-looking browser tabs when scanning multi-window browsers.
                if isBrowser(bundleID: hostApp?.bundleIdentifier ?? bundleID) {
                    if looksLikeCallTab(raw) {
                        return (cleanApp, cleaned)
                    }
                } else {
                    return (cleanApp, cleaned)
                }
            }
        }
        return (cleanApp, nil)
    }

    /// Fallback meeting title from any active call app when `CalendarService` finds no scheduled event.
    static func activeCallFallbackTitle() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let procs = IdleCallDetector.activeCallProcesses()
        for p in procs {
            if let cls = IdleCallPolicy.classify(p, ownPID: getpid()) {
                let info = describeCall(pid: p.pid, bundleID: p.bundleID, fallbackAppName: cls.defaultAppName)
                if let title = info.meetingTitle, !title.isEmpty {
                    return title
                }
            }
        }
        return nil
    }

    private static func resolveHostApplication(pid: pid_t, bundleID: String?) -> NSRunningApplication? {
        if let direct = NSRunningApplication(processIdentifier: pid), direct.activationPolicy == .regular {
            return direct
        }
        let lower = (bundleID ?? "").lowercased()
        for entry in hostBundleMap where lower.contains(entry.helperPrefix) {
            if let host = NSRunningApplication.runningApplications(withBundleIdentifier: entry.hostBundleID).first {
                return host
            }
        }
        return NSRunningApplication(processIdentifier: pid)
    }

    private static func isBrowser(bundleID: String?) -> Bool {
        let lower = (bundleID ?? "").lowercased()
        return lower.contains("chrome") || lower.contains("safari") || lower.contains("webkit")
            || lower.contains("thebrowser") || lower.contains("firefox") || lower.contains("brave")
            || lower.contains("edgemac")
    }

    private static func looksLikeCallTab(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("meet") || lower.contains("zoom") || lower.contains("huddle")
            || lower.contains("teams") || lower.contains("call") || lower.contains("tuple")
            || lower.contains("around") || lower.contains("discord")
    }

    private static func windowTitles(for pid: pid_t) -> [String] {
        let appEl = AXUIElementCreateApplication(pid)
        var out: [String] = []
        var focusedWin: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedWin) == .success,
           let fw = focusedWin, CFGetTypeID(fw) == AXUIElementGetTypeID(),
           let t = title(of: fw as! AXUIElement) {
            out.append(t)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let arr = windowsRef as? [AXUIElement] {
            for w in arr.prefix(8) {
                if let t = title(of: w), !out.contains(t) { out.append(t) }
            }
        }
        return out
    }

    private static func title(of window: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &ref) == .success,
              let s = ref as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
