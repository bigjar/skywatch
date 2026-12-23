import Foundation
import AppKit
import ApplicationServices

enum AXTreeInspector {
    private static let usefulRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXLink", "AXMenuItem",
        "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXComboBox", "AXTab", "AXTabGroup", "AXSlider", "AXStaticText",
        "AXCell", "AXRow", "AXOutlineRow", "AXToolbar", "AXImage",
        "AXIncrementor", "AXSegmentedControl", "AXDisclosureTriangle"
    ]

    static func captureActiveWindowSnapshot(maxElements: Int = 180, maxDepth: Int = 10) -> AXWindowSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let myPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != myPid else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var focusedWindowRef: CFTypeRef?
        var targetWindow: AXUIElement?

        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
           let ref = focusedWindowRef {
            targetWindow = (ref as! AXUIElement)
        } else {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let first = windows.first {
                targetWindow = first
            }
        }

        guard let window = targetWindow else { return nil }
        let windowTitle = copyString(window, kAXTitleAttribute) ?? ""
        let windowFrame = copyFrame(window).map { WireRect($0) }

        var results: [AXElementNode] = []
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visitedCount = 0
        let maxVisited = 1200

        while !queue.isEmpty && results.count < maxElements && visitedCount < maxVisited {
            let (elem, depth) = queue.removeFirst()
            visitedCount += 1

            let role = copyString(elem, kAXRoleAttribute) ?? "AXUnknown"
            let subrole = copyString(elem, kAXSubroleAttribute)
            let title = copyString(elem, kAXTitleAttribute)
            let desc = copyString(elem, kAXDescriptionAttribute)
            let enabled = copyBool(elem, kAXEnabledAttribute) ?? true

            let isSecure = subrole == "AXSecureTextField"
            let rawValue: String? = isSecure ? "[REDACTED_PASSWORD]" : copyShortValue(elem)

            if depth > 0, let frame = copyFrame(elem), frame.width >= 4, frame.height >= 4 {
                let hasText = !(title?.isEmpty ?? true) || !(desc?.isEmpty ?? true) || !(rawValue?.isEmpty ?? true)
                if usefulRoles.contains(role) && (hasText || role == "AXTextField" || role == "AXTextArea" || role == "AXButton") {
                    results.append(
                        AXElementNode(
                            id: "ax_\(results.count)",
                            role: role,
                            subrole: subrole,
                            title: title?.prefix(120).description,
                            description: desc?.prefix(120).description,
                            value: rawValue?.prefix(120).description,
                            frame: WireRect(frame),
                            enabled: enabled
                        )
                    )
                }
            }

            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(64) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }

        return AXWindowSnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleId: app.bundleIdentifier ?? "",
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            elements: results
        )
    }

    static func focusedSecureFieldRects() -> [CGRect] {
        guard AXIsProcessTrusted() else { return [] }
        var rects: [CGRect] = []
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            let elem = ref as! AXUIElement
            let subrole = copyString(elem, kAXSubroleAttribute) ?? ""
            let title = (copyString(elem, kAXTitleAttribute) ?? "").lowercased()
            let desc = (copyString(elem, kAXDescriptionAttribute) ?? "").lowercased()
            if subrole == "AXSecureTextField" || title.contains("password") || desc.contains("password") {
                if let frame = copyFrame(elem), frame.width > 0, frame.height > 0 {
                    rects.append(frame.insetBy(dx: -4, dy: -4))
                }
            }
        }
        return rects
    }

    // MARK: - Helpers

    private static func copyString(_ elem: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let str = ref as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func copyShortValue(_ elem: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let str = ref as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let num = ref as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func copyBool(_ elem: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success, let num = ref as? NSNumber else {
            return nil
        }
        return num.boolValue
    }

    private static func copyFrame(_ elem: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }
}
