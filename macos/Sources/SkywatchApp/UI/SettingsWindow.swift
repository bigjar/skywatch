import SwiftUI
import AppKit

struct PreferencesView: View {
    @ObservedObject var vm: HUDViewModel
    let onSaveSettings: (SettingsUpdatePayload) -> Void
    let onUpdateAppAuth: (String, String?, String) -> Void
    let onOpenOnboarding: () -> Void

    @State private var geminiKeyInput: String = ""
    @State private var openaiKeyInput: String = ""
    @State private var geminiLiveModel: String = ""
    @State private var geminiVisionModel: String = ""
    @State private var openaiRealtimeModel: String = ""
    @State private var openaiVisionModel: String = ""
    @State private var ollamaBaseUrl: String = "http://127.0.0.1:11434/v1"
    @State private var ollamaModel: String = "qwen2.5vl:7b"
    @State private var sttMode: String = "auto"
    @State private var whisperLocalUrl: String = "http://127.0.0.1:8178/v1/audio/transcriptions"
    @State private var requireAppAuth: Bool = true
    @State private var blockedAppsText: String = ""
    @State private var saveToast: String? = nil

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("通用", systemImage: "slider.horizontal.3") }

            modelsTab
                .tabItem { Label("模型与离线", systemImage: "cpu") }

            privacyTab
                .tabItem { Label("隐私与白名单", systemImage: "lock.shield") }

            diagnosticsTab
                .tabItem { Label("诊断与 MCP", systemImage: "waveform.path.ecg") }
        }
        .padding(18)
        .frame(width: 600, height: 500)
        .onAppear(perform: hydrateFromState)
        .onChange(of: vm.settingsState?.auditLogPath) { _, _ in hydrateFromState() }
        .onChange(of: vm.settingsState?.requireAppAuth) { _, val in
            if let val { requireAppAuth = val }
        }
    }

    private var generalTab: some View {
        Form {
            Section("执行模式与节奏") {
                Picker("默认模式", selection: $vm.mode) {
                    Text("引导（只画框讲解，不操作）").tag(AgentMode.guide)
                    Text("后台（不抢鼠标 / 不切焦点，AX + PostToPid）").tag(AgentMode.background)
                    Text("操控（真实鼠标键盘执行）").tag(AgentMode.act)
                }
                .onChange(of: vm.mode) { _, _ in vm.onConfigChanged?() }

                Picker("点击节奏", selection: $vm.pacing) {
                    ForEach(ActionPacing.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .onChange(of: vm.pacing) { _, _ in vm.onConfigChanged?() }

                Toggle("启用多步规划器", isOn: $vm.plannerEnabled)
                    .onChange(of: vm.plannerEnabled) { _, _ in vm.onConfigChanged?() }

                Toggle("轻柔音效提示", isOn: $vm.soundCuesEnabled)
            }

            Section("快捷键与初始化") {
                LabeledContent("呼出/隐藏悬浮条", value: "Option + Space")
                LabeledContent("紧急急停", value: "Esc（操控模式下动鼠标也可急停）")
                Button("重新打开初始化向导", action: onOpenOnboarding)
            }
        }
        .formStyle(.grouped)
    }

    private var modelsTab: some View {
        Form {
            Section("云端 API Key（仅存本地 brain/.env，0600 权限）") {
                HStack(spacing: 8) {
                    SecureField(
                        vm.settingsState?.hasGeminiKey == true
                            ? "Gemini Key（已配置 \(vm.settingsState?.geminiKeyHint ?? "")）"
                            : "输入 Gemini API Key (AIza...)",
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
                            ? "OpenAI Key（已配置 \(vm.settingsState?.openaiKeyHint ?? "")）"
                            : "输入 OpenAI API Key (sk-...)",
                        text: $openaiKeyInput
                    )
                    Button("粘贴") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            openaiKeyInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .controlSize(.small)
                }
                TextField("OpenAI 视觉/执行模型", text: $openaiVisionModel)
                TextField("Gemini 视觉/执行模型", text: $geminiVisionModel)
            }

            Section("本地离线 Ollama（完全不出本机，无需 API Key）") {
                TextField("Ollama Base URL", text: $ollamaBaseUrl)
                TextField("Ollama 视觉模型（如 qwen2.5vl:7b / llava）", text: $ollamaModel)
            }

            Section("语音转文字 (Push-to-Talk STT)") {
                Picker("语音识别后端", selection: $sttMode) {
                    Text("自动（优先当前云端，无 Key 时回退本地 Whisper）").tag("auto")
                    Text("OpenAI (gpt-4o-transcribe)").tag("openai")
                    Text("Gemini STT").tag("gemini")
                    Text("本地离线 Whisper（仅限 127.0.0.1 回环）").tag("whisper_local")
                }
                TextField("本地 Whisper 地址（仅允许本机回环）", text: $whisperLocalUrl)
            }

            HStack {
                if let saveToast {
                    Text(saveToast)
                        .font(.system(size: 11.5))
                        .foregroundColor(.green)
                }
                Spacer()
                Button("保存并热重载引擎") {
                    saveModelSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
    }

    private var privacyTab: some View {
        Form {
            Section("按 App 首次授权白名单（Skyfall 级防护）") {
                Toggle("首次操控新应用前弹窗询问（本次允许 / 始终允许 / 仅引导）", isOn: $requireAppAuth)
                    .onChange(of: requireAppAuth) { _, val in
                        onSaveSettings(SettingsUpdatePayload(requireAppAuth: val))
                    }

                let entries = vm.settingsState?.appPermissions ?? []
                if entries.isEmpty {
                    Text("暂无已保存的应用授权记录。首次操控某个应用时，屏幕会弹出授权卡片。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(entries) { entry in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.appName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(entry.bundleId)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(
                                get: { entry.decision },
                                set: { newDecision in
                                    onUpdateAppAuth(entry.bundleId, entry.appName, newDecision)
                                }
                            )) {
                                Text("始终允许").tag("always_allow")
                                Text("仅引导").tag("guide_only")
                            }
                            .labelsHidden()
                            .frame(width: 108)

                            Button(role: .destructive) {
                                onUpdateAppAuth(entry.bundleId, entry.appName, "remove")
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.borderless)
                            .help("移除此应用记录，下次操控时重新询问")
                        }
                    }
                }
            }

            Section("录屏黑名单（Compositor 级排除，每行一个 Bundle ID）") {
                TextEditor(text: $blockedAppsText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(height: 84)
                HStack {
                    Spacer()
                    Button("应用黑名单") {
                        let list = blockedAppsText
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        onSaveSettings(SettingsUpdatePayload(privacyBlockedApps: list))
                        saveToast = "录屏黑名单已更新"
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("操作审计日志") {
                HStack {
                    Text(vm.settingsState?.auditLogPath ?? "~/.skywatch/audit.jsonl")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("在访达中显示") {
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
            Section("运行状态") {
                LabeledContent("引擎连接", value: vm.isConnected ? "已连接" : "未连接")
                LabeledContent("当前通道", value: vm.provider.displayName)
                LabeledContent("当前模型", value: vm.activeModelName.isEmpty ? "—" : vm.activeModelName)
                LabeledContent("当前模式", value: vm.mode.displayName)
                LabeledContent("已检测显示器", value: "\(NSScreen.screens.count) 块")
            }

            Section("MCP Server 接入（供 Claude Code / Codex / Cursor 调用）") {
                Text("通过标准 stdio 启动 skywatch-mcp，即可复用本机运行中的 Skywatch 后台执行、白名单与屏幕画框能力。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                HStack {
                    Text("uv --directory ~/Documents/code/skywatch/brain run skywatch-mcp")
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                    Spacer()
                    Button("复制命令") {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString("uv --directory /Users/wangjie/Documents/code/skywatch/brain run skywatch-mcp", forType: .string)
                        saveToast = "已复制 MCP 命令"
                    }
                    .controlSize(.small)
                }
            }

            Section("定位命中统计") {
                LabeledContent("L1 AX 树直接命中 (<50ms)", value: "\(vm.metrics.axHits)")
                LabeledContent("L2 Set-of-Mark 命中", value: "\(vm.metrics.somHits)")
                LabeledContent("L2 视觉模型命中", value: "\(vm.metrics.visionHits)")
                LabeledContent("已完成动作数", value: "\(vm.metrics.actionsOk)")
            }

            Section("视觉叠加层验证") {
                HStack {
                    Button("运行画框演示") { vm.onTestOverlay?() }
                    Button("清除画框") { vm.onClearOverlay?() }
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
        if let u = st.ollamaBaseUrl, !u.isEmpty { ollamaBaseUrl = u }
        if let m = st.ollamaModel, !m.isEmpty { ollamaModel = m }
        if let s = st.sttMode, !s.isEmpty { sttMode = s }
        if let w = st.whisperLocalUrl, !w.isEmpty { whisperLocalUrl = w }
        if let r = st.requireAppAuth { requireAppAuth = r }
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
            ollamaBaseUrl: ollamaBaseUrl.isEmpty ? nil : ollamaBaseUrl,
            ollamaModel: ollamaModel.isEmpty ? nil : ollamaModel,
            sttMode: sttMode,
            whisperLocalUrl: whisperLocalUrl.isEmpty ? nil : whisperLocalUrl,
            plannerEnabled: vm.plannerEnabled,
            requireAppAuth: requireAppAuth
        )
        onSaveSettings(payload)
        geminiKeyInput = ""
        openaiKeyInput = ""
        saveToast = "已保存并热重载引擎"
    }
}

@MainActor
final class PreferencesWindowController {
    private var window: NSWindow?

    func show(
        vm: HUDViewModel,
        onSaveSettings: @escaping (SettingsUpdatePayload) -> Void,
        onUpdateAppAuth: @escaping (String, String?, String) -> Void,
        onOpenOnboarding: @escaping () -> Void
    ) {
        if let existing = window {
            existing.level = .statusBar
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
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
                onUpdateAppAuth: onUpdateAppAuth,
                onOpenOnboarding: onOpenOnboarding
            )
        )
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}
