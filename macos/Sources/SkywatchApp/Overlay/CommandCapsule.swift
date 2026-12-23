import SwiftUI
import AppKit

@MainActor
final class HUDViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var state: String = "idle"
    @Published var statusMessage: String = "Connecting to Brain..."
    @Published var transcript: String = ""
    @Published var agentText: String = ""
    @Published var latencyMs: Int? = nil

    @Published var provider: AgentProvider = .gemini
    @Published var mode: AgentMode = .act
    @Published var pacing: ActionPacing = .balanced
    @Published var micEnabled: Bool = false
    @Published var screenEnabled: Bool = true
    @Published var inputText: String = ""

    @Published var hasScreenPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hasMicPermission: Bool = false
    @Published var showPermissionsPopover: Bool = false

    var onSubmitText: ((String) -> Void)?
    var onInterrupt: (() -> Void)?
    var onConfigChanged: (() -> Void)?
    var onRequestPermissions: ((PermissionKind) -> Void)?
    var onTestOverlay: (() -> Void)?
}

enum PermissionKind {
    case screenRecording
    case accessibility
    case microphone
}

struct CommandCapsuleView: View {
    @ObservedObject var vm: HUDViewModel

    var body: some View {
        VStack(spacing: 8) {
            // Top bar: status, provider, mode, toggles, emergency stop
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: statusColor.opacity(0.8), radius: 4)

                Text(vm.isConnected ? vm.state.capitalized : "Offline")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.white)

                if let ms = vm.latencyMs {
                    Text("\(ms)ms")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }

                Spacer()

                // Provider switcher
                Picker("", selection: $vm.provider) {
                    ForEach(AgentProvider.allCases) { p in
                        Text(p == .gemini ? "Gemini" : "OpenAI").tag(p)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 124)
                .onChange(of: vm.provider) { _, _ in vm.onConfigChanged?() }

                // Guide vs Act mode
                Picker("", selection: $vm.mode) {
                    ForEach(AgentMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 102)
                .onChange(of: vm.mode) { _, _ in vm.onConfigChanged?() }

                // Pacing menu
                Menu {
                    ForEach(ActionPacing.allCases) { pace in
                        Button(action: {
                            vm.pacing = pace
                            vm.onConfigChanged?()
                        }) {
                            HStack {
                                Text(pace.displayName)
                                if vm.pacing == pace {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Demo Overlay") {
                        vm.onTestOverlay?()
                    }
                } label: {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 26)

                // Permissions badge if missing any
                if !allPermissionsGranted {
                    Button(action: { vm.showPermissionsPopover.toggle() }) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.yellow)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.yellow.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $vm.showPermissionsPopover) {
                        PermissionsPopoverView(vm: vm)
                    }
                }

                // Emergency stop
                Button(action: { vm.onInterrupt?() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9))
                        Text("Esc")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color(red: 0.90, green: 0.24, blue: 0.34)))
                }
                .buttonStyle(.plain)
                .help("Interrupt current actions (Esc or move mouse)")
            }

            // Live captions / feedback row
            if !vm.agentText.isEmpty || !vm.transcript.isEmpty || !vm.statusMessage.isEmpty {
                HStack(spacing: 6) {
                    Text(captionText)
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.82))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 4)
            }

            // Input bar + Mic / Screen toggles
            HStack(spacing: 8) {
                Button(action: {
                    vm.micEnabled.toggle()
                    vm.onConfigChanged?()
                }) {
                    Image(systemName: vm.micEnabled ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(vm.micEnabled ? .black : .white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(vm.micEnabled ? Color.cyan : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("Toggle real-time voice steering")

                Button(action: {
                    vm.screenEnabled.toggle()
                    vm.onConfigChanged?()
                }) {
                    Image(systemName: vm.screenEnabled ? "rectangle.inset.filled.and.person.filled" : "eye.slash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(vm.screenEnabled ? .black : .white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(vm.screenEnabled ? Color.mint : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("Toggle live screen streaming")

                TextField("Tell Skywatch what to guide or do…", text: $vm.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.1)))
                    .onSubmit(submit)

                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(vm.inputText.trimmingCharacters(in: .whitespaces).isEmpty ? .white.opacity(0.3) : .cyan)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 560)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.5), radius: 20, y: 10)
        )
    }

    private func submit() {
        let trimmed = vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        vm.inputText = ""
        vm.onSubmitText?(trimmed)
    }

    private var allPermissionsGranted: Bool {
        vm.hasScreenPermission && vm.hasAccessibilityPermission && vm.hasMicPermission
    }

    private var captionText: String {
        if !vm.agentText.isEmpty { return "Skywatch: \(vm.agentText)" }
        if !vm.transcript.isEmpty { return "You: \(vm.transcript)" }
        return vm.statusMessage
    }

    private var statusColor: Color {
        if !vm.isConnected { return .gray }
        switch vm.state {
        case "listening": return .cyan
        case "watching": return .mint
        case "thinking": return .purple
        case "acting": return .blue
        case "confirming": return .orange
        case "paused": return .yellow
        case "error": return .red
        default: return .green
        }
    }
}

private struct PermissionsPopoverView: View {
    @ObservedObject var vm: HUDViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("macOS Permissions")
                .font(.headline)

            permissionRow(
                title: "Screen Recording",
                subtitle: "ScreenCaptureKit live stream",
                granted: vm.hasScreenPermission,
                action: { vm.onRequestPermissions?(.screenRecording) }
            )
            permissionRow(
                title: "Accessibility",
                subtitle: "AXUIElement tree, CGEvent & Esc stop",
                granted: vm.hasAccessibilityPermission,
                action: { vm.onRequestPermissions?(.accessibility) }
            )
            permissionRow(
                title: "Microphone",
                subtitle: "Real-time voice commands",
                granted: vm.hasMicPermission,
                action: { vm.onRequestPermissions?(.microphone) }
            )
        }
        .padding(14)
        .frame(width: 290)
    }

    private func permissionRow(title: String, subtitle: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(subtitle).font(.system(size: 10)).foregroundColor(.secondary)
            }
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Button("Grant", action: action)
                    .controlSize(.small)
            }
        }
    }
}

@MainActor
final class HUDWindowController {
    let window: NSPanel

    init(viewModel: HUDViewModel) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 132),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.title = "SkywatchHUD"

        let hosting = NSHostingView(rootView: CommandCapsuleView(vm: viewModel))
        panel.contentView = hosting

        self.window = panel
        positionBottomCenter()
    }

    var windowNumber: Int {
        window.windowNumber
    }

    func positionBottomCenter() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let size = NSSize(width: 580, height: 132)
        let origin = NSPoint(
            x: vf.midX - size.width / 2,
            y: vf.minY + 26
        )
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    func toggle() {
        if window.isVisible {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    func show() {
        window.orderFrontRegardless()
        window.makeKey()
    }
}
