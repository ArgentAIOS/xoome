import Foundation
import AppKit
import ScreenCaptureKit

/// Lightweight representation of a running application that's capturable
/// via ScreenCaptureKit. Used to populate the source picker.
struct RunningApp: Identifiable, Hashable {
    let bundleIdentifier: String
    let displayName: String
    let processID: pid_t

    var id: String { bundleIdentifier.isEmpty ? "pid:\(processID)" : bundleIdentifier }

    /// Icon resolved via NSRunningApplication on construction. Cached so
    /// SwiftUI doesn't have to re-fetch every redraw.
    let icon: NSImage?
}

enum AppSources {
    /// Enumerate running applications that ScreenCaptureKit considers
    /// capturable (have a bundle ID, are not the current process).
    static func list() async -> [RunningApp] {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
        } catch {
            return []
        }

        let myPid = ProcessInfo.processInfo.processIdentifier
        let apps = content.applications
            .filter {
                !$0.bundleIdentifier.isEmpty &&
                $0.processID != myPid &&
                !shouldHide(bundleId: $0.bundleIdentifier)
            }

        return apps.map { app -> RunningApp in
            let nsApp = NSRunningApplication(processIdentifier: app.processID)
            return RunningApp(
                bundleIdentifier: app.bundleIdentifier,
                displayName: app.applicationName,
                processID: app.processID,
                icon: nsApp?.icon
            )
        }
        .sorted { lhs, rhs in
            // Prioritize known meeting / browser apps at the top.
            let pri = priorityRank(lhs.bundleIdentifier) - priorityRank(rhs.bundleIdentifier)
            if pri != 0 { return pri < 0 }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Don't surface system-level helpers / loginwindow / Finder etc. — they
    /// don't produce meeting-relevant audio and just clutter the picker.
    private static let hidden: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.WindowManager",
        "com.apple.notificationcenterui",
        "com.apple.WebKit.WebContent",
        "com.apple.coreservices.uiagent",
    ]

    private static func shouldHide(bundleId: String) -> Bool {
        if hidden.contains(bundleId) { return true }
        // Hide background helpers / agents
        if bundleId.contains(".helper") || bundleId.contains(".agent") { return true }
        if bundleId.hasPrefix("com.apple.WebKit.") { return true }
        return false
    }

    /// Lower number = higher in the picker. Browsers + conferencing apps
    /// surface first, then everything else alphabetical.
    private static func priorityRank(_ bundleId: String) -> Int {
        let priority: [String: Int] = [
            "com.brave.Browser": 0,
            "com.google.Chrome": 1,
            "com.apple.Safari": 2,
            "org.mozilla.firefox": 3,
            "com.microsoft.edgemac": 4,
            "us.zoom.xos": 10,
            "com.microsoft.teams2": 11,
            "com.microsoft.teams": 11,
            "com.hnc.Discord": 12,
            "com.tinyspeck.slackmacgap": 13,
            "com.apple.FaceTime": 14,
            "com.spotify.client": 20,
            "com.apple.Music": 21,
        ]
        return priority[bundleId] ?? 100
    }
}
