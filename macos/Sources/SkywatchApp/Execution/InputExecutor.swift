import Foundation
import AppKit
import CoreGraphics
import Carbon

struct ExecutionOutcome {
    var ok: Bool
    var error: String?
    var output: String?
    var uiChanged: Bool
    var postAx: AXWindowSnapshot?
}

final class InputExecutor {
    /// Custom magic tag written to CGEvent.eventSourceUserData so SafetyMonitor
    /// ignores Skywatch's own synthetic pointer/key events.
    static let syntheticEventMagic: Int64 = 0x534B5957 // "SKYW"

    private let source = CGEventSource(stateID: .hidSystemState)

    func execute(
        _ cmd: ActionCommandPayload,
        isStillValid: () -> Bool,
        onPointerPreview: ((CGPoint, String?, Bool) -> Void)?
    ) async -> ExecutionOutcome {
        guard isStillValid() else {
            return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
        }

        // Pure software / hybrid OS tools that don't require pointer movement
        switch cmd.kind {
        case "wait":
            let ms = max(0, min(cmd.ms ?? 250, 10_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            let valid = isStillValid()
            return ExecutionOutcome(ok: valid, error: valid ? nil : "interrupted", output: nil, uiChanged: false, postAx: nil)

        case "open_app":
            guard let appName = cmd.appName, !appName.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_app_name", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, err) = await ApplicationResolver.openAndRaise(named: appName)
            let postAx = await capturePostActionAX(shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 320)
            return ExecutionOutcome(ok: ok, error: err, output: nil, uiChanged: ok, postAx: postAx)

        case "el_press":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let preAx = AXTreeInspector.captureActiveWindowSnapshot(maxElements: 120)
            let (pressed, frame) = AXTreeInspector.pressRegisteredElement(index: num)
            if pressed {
                if let frame {
                    onPointerPreview?(CGPoint(x: frame.midX, y: frame.midY), "press #\(num)", true)
                }
                let postAx = await capturePostActionAX(shouldVerify: cmd.verifyAfter ?? true, delayMs: 170)
                return ExecutionOutcome(ok: true, error: nil, output: "ax_press:#\(num)", uiChanged: computeUIChanged(pre: preAx, post: postAx), postAx: postAx)
            }
            // Fallback to coordinate click at element center if AXPress is unsupported (e.g. Electron/Web)
            if let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                onPointerPreview?(pt, "click #\(num)", true)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
                let postAx = await capturePostActionAX(shouldVerify: cmd.verifyAfter ?? true, delayMs: 170)
                return ExecutionOutcome(ok: true, error: nil, output: "click_fallback:#\(num)", uiChanged: computeUIChanged(pre: preAx, post: postAx), postAx: postAx)
            }
            return ExecutionOutcome(ok: false, error: "element_not_found:#\(num)", output: nil, uiChanged: false, postAx: nil)

        case "el_focus":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let (focused, frame) = AXTreeInspector.focusRegisteredElement(index: num)
            if !focused, let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            }
            return ExecutionOutcome(ok: focused || frame != nil, error: (focused || frame != nil) ? nil : "element_not_found:#\(num)", output: nil, uiChanged: true, postAx: nil)

        case "el_type":
            guard let num = cmd.elementNum, let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_el_type_args", output: nil, uiChanged: false, postAx: nil)
            }
            let (focused, frame) = AXTreeInspector.focusRegisteredElement(index: num)
            if !focused, let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                onPointerPreview?(pt, "type #\(num)", true)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            let (typedOk, typedErr) = await pasteViaClipboardPreservingContents(text, isStillValid: isStillValid)
            let postAx = await capturePostActionAX(shouldVerify: typedOk && (cmd.verifyAfter ?? true), delayMs: 160)
            return ExecutionOutcome(ok: typedOk, error: typedErr, output: nil, uiChanged: typedOk, postAx: postAx)

        case "open_url":
            guard let rawUrl = cmd.url, let url = URL(string: rawUrl) else {
                return ExecutionOutcome(ok: false, error: "invalid_url", output: nil, uiChanged: false, postAx: nil)
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            let postAx = await capturePostActionAX(shouldVerify: opened && (cmd.verifyAfter ?? true), delayMs: 320)
            return ExecutionOutcome(ok: opened, error: opened ? nil : "failed_to_open_url", output: rawUrl, uiChanged: opened, postAx: postAx)

        case "clipboard_read":
            let text = await MainActor.run { NSPasteboard.general.string(forType: .string) ?? "" }
            return ExecutionOutcome(ok: true, error: nil, output: text, uiChanged: false, postAx: nil)

        case "clipboard_write":
            let text = cmd.text ?? ""
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return ExecutionOutcome(ok: true, error: nil, output: "copied_\(text.count)_chars", uiChanged: false, postAx: nil)

        case "applescript":
            guard let script = cmd.script, !script.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_script", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, output, err) = await runAppleScript(script)
            let postAx = await capturePostActionAX(shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 180)
            return ExecutionOutcome(ok: ok, error: err, output: output, uiChanged: ok, postAx: postAx)

        default:
            break
        }

        guard PermissionManager.hasAccessibility() else {
            return ExecutionOutcome(ok: false, error: "accessibility_permission_required", output: nil, uiChanged: false, postAx: nil)
        }

        let preAx = (cmd.verifyAfter ?? true) ? AXTreeInspector.captureActiveWindowSnapshot(maxElements: 120) : nil

        // Smooth human-like pointer glide + visual preview before click
        if let x = cmd.x, let y = cmd.y {
            let targetPt = CGPoint(x: x, y: y)
            let isClick = cmd.kind == "click" || cmd.kind == "double_click" || cmd.kind == "right_click"
            onPointerPreview?(targetPt, cmd.kind, false)

            let glideOk = await smoothGlideCursor(to: targetPt, isStillValid: isStillValid)
            guard glideOk else {
                return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
            }

            if let delay = cmd.previewMs, delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            }
            guard isStillValid() else {
                return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
            }
            if isClick {
                onPointerPreview?(targetPt, nil, true)
            }
        }

        var ok = true
        var err: String? = nil

        switch cmd.kind {
        case "move":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            postMouse(type: .mouseMoved, at: CGPoint(x: x, y: y), button: .left)

        case "click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)

        case "double_click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 2)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 2)

        case "right_click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .rightMouseDown, at: pt, button: .right, clickCount: 1)
            postMouse(type: .rightMouseUp, at: pt, button: .right, clickCount: 1)

        case "drag":
            guard let x = cmd.x, let y = cmd.y, let toX = cmd.toX, let toY = cmd.toY else {
                return ExecutionOutcome(ok: false, error: "missing_drag_coords", output: nil, uiChanged: false, postAx: nil)
            }
            let start = CGPoint(x: x, y: y)
            let end = CGPoint(x: toX, y: toY)
            postMouse(type: .leftMouseDown, at: start, button: .left)
            let steps = 16
            for i in 1...steps {
                guard isStillValid() else {
                    postMouse(type: .leftMouseUp, at: end, button: .left)
                    return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
                }
                let t = easeOutCubic(CGFloat(i) / CGFloat(steps))
                let cur = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                postMouse(type: .leftMouseDragged, at: cur, button: .left)
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            postMouse(type: .leftMouseUp, at: end, button: .left)

        case "scroll":
            let dy = Int32(cmd.dy ?? 0)
            let dx = Int32(cmd.dx ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                tag(ev)
                ev.post(tap: .cghidEventTap)
            }

        case "type_text":
            guard let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_text", output: nil, uiChanged: false, postAx: nil)
            }
            let needsIMEBypass = text.contains(where: { !$0.isASCII }) || text.count > 12
            if needsIMEBypass {
                (ok, err) = await pasteViaClipboardPreservingContents(text, isStillValid: isStillValid)
            } else {
                (ok, err) = await typeASCIIUnicode(text, isStillValid: isStillValid)
            }

        case "hotkey":
            guard let keys = cmd.keys, !keys.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_keys", output: nil, uiChanged: false, postAx: nil)
            }
            (ok, err) = postHotkey(keys)

        default:
            ok = false
            err = "unsupported_action_\(cmd.kind)"
        }

        // Closed-loop post-action AX observation
        let shouldVerify = ok && (cmd.verifyAfter ?? true) && cmd.kind != "move"
        let postAx = await capturePostActionAX(shouldVerify: shouldVerify, delayMs: 170)
        let uiChanged = computeUIChanged(pre: preAx, post: postAx)
        return ExecutionOutcome(ok: ok, error: err, output: nil, uiChanged: uiChanged, postAx: postAx)
    }

    // MARK: - Smooth Glide & IME-Safe Typing

    private func smoothGlideCursor(to target: CGPoint, isStillValid: () -> Bool) async -> Bool {
        let current = CGEvent(source: nil)?.location ?? target
        let dist = hypot(target.x - current.x, target.y - current.y)
        if dist < 12 {
            postMouse(type: .mouseMoved, at: target, button: .left)
            return true
        }

        let steps = min(14, max(4, Int(dist / 85.0)))
        for i in 1...steps {
            guard isStillValid() else { return false }
            let t = easeOutCubic(CGFloat(i) / CGFloat(steps))
            let pt = CGPoint(
                x: current.x + (target.x - current.x) * t,
                y: current.y + (target.y - current.y) * t
            )
            postMouse(type: .mouseMoved, at: pt, button: .left)
            try? await Task.sleep(nanoseconds: 7_000_000)
        }
        return isStillValid()
    }

    private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let u = 1.0 - t
        return 1.0 - u * u * u
    }

    /// Saves existing clipboard, pastes text cleanly via Cmd+V (bypassing Chinese/CJK IME bugs), then restores clipboard.
    private func pasteViaClipboardPreservingContents(_ text: String, isStillValid: () -> Bool) async -> (Bool, String?) {
        guard isStillValid() else { return (false, "stale_epoch") }
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = await MainActor.run {
            let pb = NSPasteboard.general
            let backup: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in
                    guard let data = item.data(forType: type) else { return nil }
                    return (type, data)
                }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return backup
        }

        try? await Task.sleep(nanoseconds: 25_000_000)
        guard isStillValid() else { return (false, "stale_epoch") }
        let (ok, err) = postHotkey(["cmd", "v"])

        // Restore original clipboard asynchronously after target app reads pasteboard
        Task {
            try? await Task.sleep(nanoseconds: 160_000_000)
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                if !savedItems.isEmpty {
                    let restored: [NSPasteboardItem] = savedItems.map { pairs in
                        let item = NSPasteboardItem()
                        for (type, data) in pairs {
                            item.setData(data, forType: type)
                        }
                        return item
                    }
                    pb.writeObjects(restored)
                }
            }
        }

        return (ok, err)
    }

    private func typeASCIIUnicode(_ text: String, isStillValid: () -> Bool) async -> (Bool, String?) {
        for scalar in text.utf16 {
            guard isStillValid() else { return (false, "stale_epoch") }
            var ch = scalar
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                tag(down)
                tag(up)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return (true, nil)
    }

    private func capturePostActionAX(shouldVerify: Bool, delayMs: UInt64) async -> AXWindowSnapshot? {
        guard shouldVerify else { return nil }
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        return AXTreeInspector.captureActiveWindowSnapshot(maxElements: 160)
    }

    private func computeUIChanged(pre: AXWindowSnapshot?, post: AXWindowSnapshot?) -> Bool {
        guard let pre, let post else { return true }
        if pre.bundleId != post.bundleId || pre.windowTitle != post.windowTitle {
            return true
        }
        if pre.elements.count != post.elements.count {
            return true
        }
        return pre.elements.prefix(20) != post.elements.prefix(20)
    }

    // MARK: - Low-Level CGEvent & Hybrid Helpers

    private func postMouse(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tag(ev)
        ev.post(tap: .cghidEventTap)
    }

    private func postHotkey(_ keys: [String]) -> (Bool, String?) {
        var flags: CGEventFlags = []
        var mainKeyCode: CGKeyCode?

        for raw in keys {
            let k = raw.lowercased().trimmingCharacters(in: .whitespaces)
            switch k {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                mainKeyCode = keyCodeFor(k)
            }
        }

        guard let keyCode = mainKeyCode else {
            return (false, "unknown_key_\(keys.joined(separator: "+"))")
        }

        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            tag(down)
            tag(up)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return (true, nil)
        }
        return (false, "cgevent_failed")
    }

    private func runAppleScript(_ script: String) async -> (Bool, String?, String?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if proc.terminationStatus == 0 {
                        continuation.resume(returning: (true, outStr, nil))
                    } else {
                        continuation.resume(returning: (false, outStr, errStr ?? "applescript_failed"))
                    }
                } catch {
                    continuation.resume(returning: (false, nil, error.localizedDescription))
                }
            }
        }
    }

    private func openApplication(named name: String) async -> (Bool, String?) {
        let workspace = NSWorkspace.shared
        if let url = workspace.urlForApplication(withBundleIdentifier: name) {
            do {
                _ = try await workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }
        let appPaths = [
            "/Applications/\(name).app",
            "/System/Applications/\(name).app",
            "/System/Applications/Utilities/\(name).app",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(name).app").path
        ]
        for path in appPaths where FileManager.default.fileExists(atPath: path) {
            do {
                _ = try await workspace.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        do {
            try proc.run()
            proc.waitUntilExit()
            return (proc.terminationStatus == 0, proc.terminationStatus == 0 ? nil : "app_not_found_\(name)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
    }

    private func keyCodeFor(_ key: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
            "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period, ",": kVK_ANSI_Comma, ";": kVK_ANSI_Semicolon
        ]
        return map[key].map { CGKeyCode($0) }
    }
}
