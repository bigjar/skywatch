import SwiftUI
import AppKit

struct RippleEffect: Identifiable, Equatable {
    let id: String
    let point: CGPoint
    let color: Color
    let createdAt: Date
}

@MainActor
final class OverlayStore: ObservableObject {
    @Published var items: [OverlayItem] = []
    @Published var virtualCursor: CGPoint? = nil
    @Published var virtualCursorLabel: String? = nil
    @Published var ripples: [RippleEffect] = []
    @Published var pendingConfirm: ConfirmRequestPayload? = nil

    private var expiryTasks: [String: Task<Void, Never>] = [:]
    var onConfirmDecision: ((String, Bool) -> Void)?

    func applyDraw(_ payload: OverlayDrawPayload) {
        if payload.replace == true {
            clearAll(keepConfirm: true)
        }
        for item in payload.items {
            switch item.kind {
            case .cursor:
                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                    virtualCursor = CGPoint(x: item.x, y: item.y)
                    virtualCursorLabel = item.label
                }
                scheduleCursorFade(ttlMs: item.ttlMs ?? 2500)
            case .ripple:
                triggerRipple(at: CGPoint(x: item.x, y: item.y), color: colorFor(item.color))
            default:
                if let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx] = item
                } else {
                    items.append(item)
                }
                if let ttl = item.ttlMs, ttl > 0 {
                    scheduleExpiry(id: item.id, ttlMs: ttl)
                }
            }
        }
    }

    func showVirtualPointer(at point: CGPoint, label: String? = nil, ripple: Bool = false) {
        withAnimation(.spring(response: 0.18, dampingFraction: 0.85)) {
            virtualCursor = point
            virtualCursorLabel = label
        }
        if ripple {
            triggerRipple(at: point, color: .cyan)
        }
        scheduleCursorFade(ttlMs: 1800)
    }

    func triggerRipple(at point: CGPoint, color: Color = .cyan) {
        let id = UUID().uuidString
        ripples.append(RippleEffect(id: id, point: point, color: color, createdAt: Date()))
        Task {
            try? await Task.sleep(nanoseconds: 650_000_000)
            ripples.removeAll { $0.id == id }
        }
    }

    func clear(ids: [String]?) {
        if let ids {
            let idSet = Set(ids)
            items.removeAll { idSet.contains($0.id) }
            for id in ids {
                expiryTasks[id]?.cancel()
                expiryTasks.removeValue(forKey: id)
            }
        } else {
            clearAll(keepConfirm: false)
        }
    }

    func clearAll(keepConfirm: Bool = false) {
        items.removeAll()
        virtualCursor = nil
        virtualCursorLabel = nil
        for (_, task) in expiryTasks {
            task.cancel()
        }
        expiryTasks.removeAll()
        if !keepConfirm {
            pendingConfirm = nil
        }
    }

    func showConfirm(_ req: ConfirmRequestPayload) {
        pendingConfirm = req
    }

    func resolveConfirm(approved: Bool) {
        guard let req = pendingConfirm else { return }
        pendingConfirm = nil
        onConfirmDecision?(req.confirmId, approved)
    }

    private func scheduleExpiry(id: String, ttlMs: Int) {
        expiryTasks[id]?.cancel()
        expiryTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttlMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.items.removeAll { $0.id == id }
                self?.expiryTasks.removeValue(forKey: id)
            }
        }
    }

    private func scheduleCursorFade(ttlMs: Int) {
        expiryTasks["__cursor__"]?.cancel()
        expiryTasks["__cursor__"] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttlMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    self?.virtualCursor = nil
                    self?.virtualCursorLabel = nil
                }
            }
        }
    }

    func colorFor(_ color: OverlayColor?) -> Color {
        switch color ?? .sky {
        case .sky: return Color(red: 0.22, green: 0.74, blue: 0.98)
        case .amber: return Color(red: 0.98, green: 0.75, blue: 0.14)
        case .emerald: return Color(red: 0.20, green: 0.83, blue: 0.60)
        case .rose: return Color(red: 0.98, green: 0.36, blue: 0.45)
        }
    }
}

// MARK: - Full-Screen Overlay Window (Click-through except during ConfirmSheet)

@MainActor
final class OverlayWindowController {
    let window: NSPanel
    private let store: OverlayStore

    init(store: OverlayStore) {
        self.store = store
        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let panel = NSPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.title = "SkywatchOverlay"

        let hosting = NSHostingView(rootView: OverlayCanvasView(store: store))
        hosting.frame = NSRect(origin: .zero, size: screenFrame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.setFrame(screenFrame, display: true)
        panel.orderFrontRegardless()

        self.window = panel
    }

    var windowNumber: Int {
        window.windowNumber
    }

    func setInteractive(_ interactive: Bool) {
        window.ignoresMouseEvents = !interactive
        if interactive {
            window.orderFrontRegardless()
        }
    }

    func updateFrameToMainScreen() {
        guard let screen = NSScreen.main else { return }
        window.setFrame(screen.frame, display: true)
    }
}
