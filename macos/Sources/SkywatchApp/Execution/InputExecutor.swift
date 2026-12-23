import Foundation
import AppKit
import CoreGraphics
import Carbon

final class InputExecutor {
    /// Custom magic tag written to CGEvent.eventSourceUserData so SafetyMonitor
    /// ignores Skywatch's own synthetic pointer/key events.
    static let syntheticEventMagic: Int64 = 0x534B5957 // "SKYW"

    private let source = CGEventSource(stateID: .hidSystemState)

    func execute(
        _ cmd: ActionCommandPayload,
        isStillValid: () -> Bool,
        onPointerPreview: ((CGPoint, String?, Bool) -> Void)?
    ) async -> (Bool, String?) {
        guard isStillValid() else {
            return (false, "stale_epoch")
        }

        if cmd.kind == "wait" {
            let ms = max(0, min(cmd.ms ?? 250, 10_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            return (isStillValid(), isStillValid() ? nil : "interrupted")
        }

        if cmd.kind == "open_app" {
            guard let appName = cmd.appName, !appName.isEmpty else {
                return (false, "missing_app_name")
            }
            return await openApplication(named: appName)
        }

        guard PermissionManager.hasAccessibility() else {
            return (false, "accessibility_permission_required")
        }

        // Optional preview delay (Deliberate / Balanced pacing)
        if let x = cmd.x, let y = cmd.y {
            let pt = CGPoint(x: x, y: y)
            let isClick = cmd.kind == "click" || cmd.kind == "double_click" || cmd.kind == "right_click"
            onPointerPreview?(pt, cmd.kind, false)
            if let delay = cmd.previewMs, delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            }
            guard isStillValid() else { return (false, "stale_epoch") }
            if isClick {
                onPointerPreview?(pt, nil, true)
            }
        }

        switch cmd.kind {
        case "move":
            guard let x = cmd.x, let y = cmd.y else { return (false, "missing_xy") }
            postMouse(type: .mouseMoved, at: CGPoint(x: x, y: y), button: .left)
            return (true, nil)

        case "click":
            guard let x = cmd.x, let y = cmd.y else { return (false, "missing_xy") }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .mouseMoved, at: pt, button: .left)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            return (true, nil)

        case "double_click":
            guard let x = cmd.x, let y = cmd.y else { return (false, "missing_xy") }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .mouseMoved, at: pt, button: .left)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 2)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 2)
            return (true, nil)

        case "right_click":
            guard let x = cmd.x, let y = cmd.y else { return (false, "missing_xy") }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .mouseMoved, at: pt, button: .right)
            postMouse(type: .rightMouseDown, at: pt, button: .right, clickCount: 1)
            postMouse(type: .rightMouseUp, at: pt, button: .right, clickCount: 1)
            return (true, nil)

        case "drag":
            guard let x = cmd.x, let y = cmd.y, let toX = cmd.toX, let toY = cmd.toY else {
                return (false, "missing_drag_coords")
            }
            let start = CGPoint(x: x, y: y)
            let end = CGPoint(x: toX, y: toY)
            postMouse(type: .mouseMoved, at: start, button: .left)
            postMouse(type: .leftMouseDown, at: start, button: .left)
            let steps = 12
            for i in 1...steps {
                guard isStillValid() else {
                    postMouse(type: .leftMouseUp, at: end, button: .left)
                    return (false, "stale_epoch")
                }
                let t = CGFloat(i) / CGFloat(steps)
                let cur = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                postMouse(type: .leftMouseDragged, at: cur, button: .left)
                try? await Task.sleep(nanoseconds: 14_000_000)
            }
            postMouse(type: .leftMouseUp, at: end, button: .left)
            return (true, nil)

        case "scroll":
            if let x = cmd.x, let y = cmd.y {
                postMouse(type: .mouseMoved, at: CGPoint(x: x, y: y), button: .left)
            }
            let dy = Int32(cmd.dy ?? 0)
            let dx = Int32(cmd.dx ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                tag(ev)
                ev.post(tap: .cghidEventTap)
            }
            return (true, nil)

        case "type_text":
            guard let text = cmd.text else { return (false, "missing_text") }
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
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
            return (true, nil)

        case "hotkey":
            guard let keys = cmd.keys, !keys.isEmpty else { return (false, "missing_keys") }
            return postHotkey(keys)

        default:
            return (false, "unsupported_action_\(cmd.kind)")
        }
    }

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
        // Fallback via `open -a`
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
