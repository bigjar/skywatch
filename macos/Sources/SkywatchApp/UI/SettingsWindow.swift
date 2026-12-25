import SwiftUI
import AppKit

struct PreferencesView: View {
    @ObservedObject var vm: HUDViewModel
    let onSaveSettings: (SettingsUpdatePayload) -> Void
    let onOpenOnboarding: () -> Void

    @State private var geminiKeyInput: String = ""
    @State private var openaiKeyInput: String = ""
    @State private var geminiLiveModel: String = ""
    @State private var geminiVisionModel: String = ""
    @State private var openaiRealtimeModel: String = ""
    @State private var openaiVisionModel: String = ""
    @State private var blockedAppsText: String = ""
    @State private var saveToast: String? = nil

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "slider.horizontal.3") }

            modelsTab
                .tabItem { Label("Models & Keys", systemImage: "cpu") }

            privacyTab
                .tabItem { Label("Privacy & Safety", systemImage: "lock.shield") }

            diagnosticsTab
                .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }
        }
        .padding(18)
        .frame(width: 560, height: 430)
        .onAppear(perform: hydrateFromState)
        .onChange(of: vm.settingsState?.auditLogPath) { _, _ in hydrateFromState() }
    }

    private var generalTab: some View {
        Form {
            Section("Interaction & Control") {
                Picker("Default Mode", selection: $vm.mode) {
                    ForEach(AgentMode.allCases) { m in
                        Text(m == .guide ? "Guide (Overlay Only)" : "Act (Live Control)").tag(m)
                    }
                }
                .onChange(of: vm.mode) { _, _ in vm.onConfigChanged?() }

                Picker("Action Pacing", selection: $vm.pacing) {
                    ForEach(ActionPacing.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .onChange(of: vm.pacing) { _, _ in vm.onConfigChanged?() }

                Toggle("Enable Dual-Brain Multi-Step Planner", isOn: $vm.plannerEnabled)
                    .onChange(of: vm.plannerEnabled) { _, _ in vm.onConfigChanged?() }

                Toggle("Subtle Tactile Sound Cues", isOn: $vm.soundCuesEnabled)
            }

            Section("Shortcuts & Setup") {
                LabeledContent("Toggle HUD Capsule", value: "Option + Space")
                LabeledContent("Emergency Interrupt", value: "Esc or Physical Mouse Move")
                Button("Re-open Onboarding Wizard", action: onOpenOnboarding)
            }
        }
        .formStyle(.grouped)
    }

    private var modelsTab: some View {
        Form {
            Section("API Credentials (stored locally in brain/.env, 0600)") {
                HStack(spacing: 8) {
                    SecureField(
                        vm.settingsState?.hasGeminiKey == true
                            ? "Gemini Key (\(vm.settingsState?.geminiKeyHint ?? "configured"))"
                            : "Enter Gemini API Key (AIza...)",
                        text: $geminiKeyInput
                    )
                    Button("粘贴") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            geminiKeyInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .controlSize(.small)
                }
                HStack(spacing: 8) {
                    SecureField(
                        vm.settingsState?.hasOpenaiKey == true
                            ? "OpenAI Key (\(vm.settingsState?.openaiKeyHint ?? "configured"))"
                            : "Enter OpenAI API Key (sk-...)",
                        text: $openaiKeyInput
                    )
                    Button("粘贴") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            openaiKeyInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section("Model Endpoints") {
                TextField("Gemini Live Model", text: $geminiLiveModel)
                TextField("Gemini Vision / Planner Model", text: $geminiVisionModel)
                TextField("OpenAI Realtime Model", text: $openaiRealtimeModel)
                TextField("OpenAI Vision / Planner Model", text: $openaiVisionModel)
            }

            HStack {
                if let saveToast {
                    Text(saveToast)
                        .font(.system(size: 11.5))
                        .foregroundColor(.green)
                }
                Spacer()
                Button("Save & Hot-Reload Brain") {
                    saveModelSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
    }

    private var privacyTab: some View {
        Form {
            Section("Compositor-Level App Exclusion (Bundle IDs, one per line)") {
                TextEditor(text: $blockedAppsText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(height: 120)
                Text("Windows from these apps are excluded directly by ScreenCaptureKit before frames are encoded. Focused AXSecureTextField password inputs are also masked automatically.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                HStack {
                    Spacer()
                    Button("Apply Privacy Blocklist") {
                        let list = blockedAppsText
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        onSaveSettings(SettingsUpdatePayload(privacyBlockedApps: list))
                        saveToast = "Privacy blocklist updated."
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("Session Audit Log") {
                HStack {
                    Text(vm.settingsState?.auditLogPath ?? "~/.skywatch/audit.jsonl")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Reveal in Finder") {
                        let path = vm.settingsState?.auditLogPath ?? (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".skywatch/audit.jsonl").path)
                        let url = URL(fileURLWithPath: path)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var diagnosticsTab: some View {
        Form {
            Section("Runtime Status") {
                LabeledContent("Brain Connection", value: vm.isConnected ? "Connected" : "Offline")
                LabeledContent("Active Provider", value: vm.provider.displayName)
                LabeledContent("Active Model", value: vm.activeModelName.isEmpty ? "—" : vm.activeModelName)
                LabeledContent("Displays Detected", value: "\(NSScreen.screens.count)")
            }

            Section("Precision Grounding Telemetry") {
                LabeledContent("L1 AX Tree Hits (<50ms)", value: "\(vm.metrics.axHits)")
                LabeledContent("L2 Set-of-Mark Hits", value: "\(vm.metrics.somHits)")
                LabeledContent("L2 Pure Vision Hits", value: "\(vm.metrics.visionHits)")
                LabeledContent("Completed Actions", value: "\(vm.metrics.actionsOk)")
            }

            Section("Visual Verification") {
                HStack {
                    Button("Run Demo Overlay") { vm.onTestOverlay?() }
                    Button("Clear Overlays") { vm.onClearOverlay?() }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func hydrateFromState() {
        guard let st = vm.settingsState else { return }
        if geminiLiveModel.isEmpty { geminiLiveModel = st.geminiLiveModel }
        if geminiVisionModel.isEmpty { geminiVisionModel = st.geminiVisionModel }
        if openaiRealtimeModel.isEmpty { openaiRealtimeModel = st.openaiRealtimeModel }
        if openaiVisionModel.isEmpty { openaiVisionModel = st.openaiVisionModel }
        if blockedAppsText.isEmpty {
            blockedAppsText = st.privacyBlockedApps.joined(separator: "\n")
        }
    }

    private func saveModelSettings() {
        let g = geminiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let o = openaiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = SettingsUpdatePayload(
            geminiApiKey: g.isEmpty ? nil : g,
            openaiApiKey: o.isEmpty ? nil : o,
            defaultProvider: vm.provider.rawValue,
            geminiLiveModel: geminiLiveModel.isEmpty ? nil : geminiLiveModel,
            geminiVisionModel: geminiVisionModel.isEmpty ? nil : geminiVisionModel,
            openaiRealtimeModel: openaiRealtimeModel.isEmpty ? nil : openaiRealtimeModel,
            openaiVisionModel: openaiVisionModel.isEmpty ? nil : openaiVisionModel,
            plannerEnabled: vm.plannerEnabled
        )
        onSaveSettings(payload)
        geminiKeyInput = ""
        openaiKeyInput = ""
        saveToast = "Saved & hot-reloaded."
    }
}

@MainActor
final class PreferencesWindowController {
    private var window: NSWindow?

    func show(
        vm: HUDViewModel,
        onSaveSettings: @escaping (SettingsUpdatePayload) -> Void,
        onOpenOnboarding: @escaping () -> Void
    ) {
        if let existing = window {
            existing.level = .statusBar
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 430),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Skywatch 偏好设置"
        win.level = .statusBar
        win.isReleasedWhenClosed = false
        win.center()
        win.contentView = NSHostingView(
            rootView: PreferencesView(
                vm: vm,
                onSaveSettings: onSaveSettings,
                onOpenOnboarding: onOpenOnboarding
            )
        )
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}
