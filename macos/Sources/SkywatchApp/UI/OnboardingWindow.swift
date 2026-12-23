import SwiftUI
import AppKit

struct OnboardingView: View {
    @ObservedObject var vm: HUDViewModel
    let onSaveKeys: (String?, String?, AgentProvider) -> Void
    let onFinish: () -> Void

    @State private var step: Int = 0
    @State private var geminiKey: String = ""
    @State private var openaiKey: String = ""
    @State private var chosenProvider: AgentProvider = .gemini
    @State private var savedBanner: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [SkyTheme.sky, SkyTheme.skyDeep], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 42, height: 42)
                    Image(systemName: "cloud.bolt.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Skywatch")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("Real-time macOS computer use & visual guidance")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                Spacer()

                // Step indicator pills
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { idx in
                        Capsule()
                            .fill(idx <= step ? SkyTheme.sky : Color.secondary.opacity(0.25))
                            .frame(width: idx == step ? 24 : 8, height: 6)
                    }
                }
            }
            .padding(20)

            Divider()

            // Body
            Group {
                switch step {
                case 0: permissionsStep
                case 1: modelsStep
                default: readyStep
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            // Footer
            HStack {
                if step > 0 {
                    Button("Back") {
                        withAnimation(.easeInOut(duration: 0.2)) { step -= 1 }
                    }
                } else {
                    Button("Skip for now", action: onFinish)
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if step < 2 {
                    Button(step == 1 ? "Save & Continue" : "Continue") {
                        if step == 1 {
                            saveKeysIfEntered()
                        }
                        withAnimation(.easeInOut(duration: 0.2)) { step += 1 }
                    }
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Start Using Skywatch", action: onFinish)
                        .keyboardShortcut(.return, modifiers: [])
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
        }
        .frame(width: 560, height: 450)
        .onAppear {
            chosenProvider = vm.provider
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Step 1 · Grant macOS Permissions")
                .font(.system(size: 15, weight: .semibold))
            Text("Skywatch runs natively on your Mac. Password fields and privacy-blocked apps are automatically masked before frames leave your device.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            VStack(spacing: 10) {
                permCard(
                    icon: "rectangle.dashed.badge.record",
                    title: "Screen Recording",
                    desc: "Stream desktop frames via ScreenCaptureKit (excludes Skywatch overlays).",
                    granted: vm.hasScreenPermission,
                    action: { vm.onRequestPermissions?(.screenRecording) }
                )
                permCard(
                    icon: "accessibility",
                    title: "Accessibility",
                    desc: "Read UI controls (AXUIElement), execute clicks, and enable Esc / mouse takeover.",
                    granted: vm.hasAccessibilityPermission,
                    action: { vm.onRequestPermissions?(.accessibility) }
                )
                permCard(
                    icon: "mic.fill",
                    title: "Microphone",
                    desc: "Full-duplex voice steering with hardware acoustic echo cancellation.",
                    granted: vm.hasMicPermission,
                    action: { vm.onRequestPermissions?(.microphone) }
                )
            }
        }
    }

    private var modelsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Step 2 · Connect Gemini & OpenAI")
                .font(.system(size: 15, weight: .semibold))
            Text("Add at least one API key (saved locally to brain/.env with 0600 permissions). You can switch providers anytime from the HUD.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Gemini API Key").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if vm.settingsState?.hasGeminiKey == true {
                        Text("Configured (\(vm.settingsState?.geminiKeyHint ?? ""))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.green)
                    }
                }
                SecureField("AIza... (leave empty to keep existing)", text: $geminiKey)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("OpenAI API Key").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if vm.settingsState?.hasOpenaiKey == true {
                        Text("Configured (\(vm.settingsState?.openaiKeyHint ?? ""))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.green)
                    }
                }
                SecureField("sk-... (leave empty to keep existing)", text: $openaiKey)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("Default Live Provider").font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("", selection: $chosenProvider) {
                    ForEach(AgentProvider.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            if let savedBanner {
                Text(savedBanner)
                    .font(.system(size: 11.5))
                    .foregroundColor(.green)
            }
        }
    }

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Step 3 · You're Ready")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 10) {
                tipRow(icon: "command", title: "Option + Space", desc: "Summon or hide the floating Skywatch Command Capsule anytime.")
                tipRow(icon: "sparkles", title: "Guide vs. Act Mode", desc: "Use Guide for visual arrows, highlights, and spotlights; switch to Act for live execution.")
                tipRow(icon: "hand.raised.fill", title: "Instant Takeover Safety", desc: "Press Esc or move your physical mouse to immediately halt any active action.")
            }

            HStack(spacing: 12) {
                Button(action: { vm.onTestOverlay?() }) {
                    Label("Preview Visual Overlay", systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.bordered)

                Button(action: { vm.onClearOverlay?() }) {
                    Text("Clear Overlay")
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding(.top, 4)
        }
    }

    private func permCard(icon: String, title: String, desc: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(granted ? .green : SkyTheme.sky)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(desc).font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.green)
            } else {
                Button("Grant", action: action)
                    .controlSize(.small)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func tipRow(icon: String, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundColor(SkyTheme.sky)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(desc).font(.system(size: 11.5)).foregroundColor(.secondary)
            }
        }
    }

    private func saveKeysIfEntered() {
        let g = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let o = openaiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        onSaveKeys(g.isEmpty ? nil : g, o.isEmpty ? nil : o, chosenProvider)
        if !g.isEmpty || !o.isEmpty {
            savedBanner = "Saved securely to brain/.env and reconnecting Brain..."
            geminiKey = ""
            openaiKey = ""
        }
    }
}

@MainActor
final class OnboardingWindowController {
    private var window: NSWindow?

    func show(
        vm: HUDViewModel,
        onSaveKeys: @escaping (String?, String?, AgentProvider) -> Void
    ) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 450),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Skywatch Setup"
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.center()

        let view = OnboardingView(
            vm: vm,
            onSaveKeys: onSaveKeys,
            onFinish: { [weak win] in
                win?.orderOut(nil)
            }
        )
        win.contentView = NSHostingView(rootView: view)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}
