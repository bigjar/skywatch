import Foundation
import AppKit
import ApplicationServices

/// Resolves macOS apps across filenames, bundle IDs, running localized names,
/// and all localized InfoPlist.strings (e.g. "移动办公", "微信", "备忘录", "访达"),
/// then activates and unminimizes/raises the app window reliably.
enum ApplicationResolver {
    private static let appDirectories: [String] = [
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
    ]

    static func openAndRaise(named rawQuery: String) async -> (Bool, String?, pid_t?) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return (false, "missing_app_name", nil) }

        let workspace = NSWorkspace.shared

        // 1. Check already-running applications first (exact match on localizedName, bundleID, or filename)
        let running = workspace.runningApplications
        if let app = matchRunningApp(query, in: running) {
            let ok = await activateAndRaise(app: app)
            if ok { return (true, nil, app.processIdentifier) }
        }

        // 2. Check exact bundle ID via LaunchServices
        if let url = workspace.urlForApplication(withBundleIdentifier: query) {
            return await launchAndRaise(url: url, activate: true)
        }

        // 3. Scan installed .app bundles (identity match first, then localized InfoPlist.strings match)
        if let url = findInstalledAppURL(matching: query) {
            return await launchAndRaise(url: url, activate: true)
        }

        // 4. Fallback to `/usr/bin/open -a`
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", query]
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let app = matchRunningApp(query, in: workspace.runningApplications) {
                    _ = await activateAndRaise(app: app)
                    return (true, nil, app.processIdentifier)
                }
                return (true, nil, nil)
            }
            return (false, "app_not_found:\(query)", nil)
        } catch {
            return (false, error.localizedDescription, nil)
        }
    }

    /// Launches or attaches to an app in the background WITHOUT activating or stealing user focus.
    static func openInBackground(named rawQuery: String) async -> (Bool, String?, pid_t?) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return (false, "missing_app_name", nil) }

        let workspace = NSWorkspace.shared
        if let app = matchRunningApp(query, in: workspace.runningApplications) {
            // Unminimize via AX if needed, without stealing frontmost activation
            if AXIsProcessTrusted() {
                let appEl = AXUIElementCreateApplication(app.processIdentifier)
                var windowsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                   let windows = windowsRef as? [AXUIElement],
                   let firstWin = windows.first {
                    AXUIElementSetAttributeValue(firstWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
            }
            return (true, nil, app.processIdentifier)
        }

        if let url = workspace.urlForApplication(withBundleIdentifier: query) {
            return await launchAndRaise(url: url, activate: false)
        }

        if let url = findInstalledAppURL(matching: query) {
            return await launchAndRaise(url: url, activate: false)
        }

        // Fallback to `/usr/bin/open -g -a` (-g opens in background without bringing to front)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", query]
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                let pid = matchRunningApp(query, in: workspace.runningApplications)?.processIdentifier
                return (true, nil, pid)
            }
            return (false, "app_not_found:\(query)", nil)
        } catch {
            return (false, error.localizedDescription, nil)
        }
    }

    private static func matchRunningApp(_ query: String, in apps: [NSRunningApplication]) -> NSRunningApplication? {
        func eq(_ s: String?) -> Bool {
            guard let s else { return false }
            return s.caseInsensitiveCompare(query) == .orderedSame
        }
        // Exact match first
        if let exact = apps.first(where: {
            eq($0.localizedName) ||
            eq($0.bundleIdentifier) ||
            eq($0.bundleURL?.deletingPathExtension().lastPathComponent)
        }) {
            return exact
        }
        // Substring fallback only for regular GUI apps when unambiguous
        let guiApps = apps.filter { $0.activationPolicy == .regular }
        let partials = guiApps.filter {
            ($0.localizedName?.localizedCaseInsensitiveContains(query) ?? false) ||
            ($0.bundleURL?.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveContains(query) ?? false)
        }
        return partials.count == 1 ? partials.first : nil
    }

    private static func findInstalledAppURL(matching query: String) -> URL? {
        let fm = FileManager.default
        var identityHits: [URL] = []
        var localizedHits: [URL] = []
        var partialHits: [URL] = []

        func eq(_ candidate: String?) -> Bool {
            candidate?.caseInsensitiveCompare(query) == .orderedSame
        }

        for dir in appDirectories {
            guard let entries = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: dir),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in entries where url.pathExtension.lowercased() == "app" {
                let baseName = url.deletingPathExtension().lastPathComponent
                if eq(url.lastPathComponent) || eq(baseName) {
                    identityHits.append(url)
                    continue
                }
                guard let bundle = Bundle(url: url) else { continue }
                if eq(bundle.bundleIdentifier) {
                    identityHits.append(url)
                    continue
                }
                let keys = ["CFBundleDisplayName", "CFBundleName"]
                if keys.contains(where: { eq(bundle.infoDictionary?[$0] as? String) }) {
                    identityHits.append(url)
                    continue
                }

                // Check all localized InfoPlist.strings (zh-Hans, zh_CN, en, etc.)
                var matchedLocalized = false
                for tag in bundle.localizations where tag != "Base" {
                    guard let lprojURL = bundle.url(forResource: tag, withExtension: "lproj"),
                          let lprojBundle = Bundle(url: lprojURL) else { continue }
                    for key in keys {
                        let val = lprojBundle.localizedString(forKey: key, value: nil, table: "InfoPlist")
                        if val != key && eq(val) {
                            localizedHits.append(url)
                            matchedLocalized = true
                            break
                        }
                    }
                    if matchedLocalized { break }
                }

                if !matchedLocalized {
                    let displayName = fm.displayName(atPath: url.path)
                    if eq(displayName) {
                        localizedHits.append(url)
                    } else if displayName.localizedCaseInsensitiveContains(query) || baseName.localizedCaseInsensitiveContains(query) {
                        partialHits.append(url)
                    }
                }
            }
        }

        if let first = identityHits.first { return first }
        if let first = localizedHits.first { return first }
        if partialHits.count == 1 { return partialHits.first }
        return nil
    }

    private static func launchAndRaise(url: URL, activate: Bool) async -> (Bool, String?, pid_t?) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        cfg.hidesOthers = false
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            try? await Task.sleep(nanoseconds: 220_000_000)
            if activate {
                _ = await activateAndRaise(app: app)
            }
            return (true, nil, app.processIdentifier)
        } catch {
            return (false, error.localizedDescription, nil)
        }
    }

    private static func activateAndRaise(app: NSRunningApplication) async -> Bool {
        await MainActor.run {
            app.unhide()
            if #available(macOS 14.0, *) {
                app.activate(options: [.activateAllWindows])
            } else {
                app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            }
        }

        // Also reopen via LaunchServices URL if the app is running with all windows closed/minimized
        if let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }

        // Unminimize & raise via Accessibility API so windows reliably pop to front
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let firstWin = windows.first {
                AXUIElementSetAttributeValue(firstWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(firstWin, kAXRaiseAction as CFString)
            }
        }

        return true
    }
}
