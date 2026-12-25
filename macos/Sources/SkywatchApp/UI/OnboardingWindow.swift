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
                    Text("欢迎使用 Skywatch")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("macOS 原生实时看屏与语音操控助手")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                Spacer()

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

            HStack {
                if step > 0 {
                    Button("上一步") {
                        withAnimation(.easeInOut(duration: 0.2)) { step -= 1 }
                    }
                } else {
                    Button("稍后配置", action: onFinish)
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if step < 2 {
                    Button(step == 1 ? "保存并继续" : "下一步") {
                        if step == 1 {
                            saveKeysIfEntered()
                        }
                        withAnimation(.easeInOut(duration: 0.2)) { step += 1 }
                    }
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("开始使用 Skywatch", action: onFinish)
                        .keyboardShortcut(.return, modifiers: [])
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
        }
        .frame(width: 560, height: 455)
        .onAppear {
            chosenProvider = vm.provider
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("第 1 步 · 授予 macOS 系统权限")
                .font(.system(size: 15, weight: .semibold))
            Text("应用已使用你的 Apple Development 证书签名，授予一次后后续更新无需反复重新授权。密码输入框和隐私应用会自动遮罩。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            VStack(spacing: 10) {
                permCard(
                    icon: "rectangle.dashed.badge.record",
                    title: "屏幕录制",
                    desc: "通过 ScreenCaptureKit 实时看屏（自动排除自身悬浮标注层）。",
                    granted: vm.hasScreenPermission,
                    action: { vm.onRequestPermissions?(.screenRecording) }
                )
                permCard(
                    icon: "accessibility",
                    title: "辅助功能",
                    desc: "读取界面控件坐标、执行点击输入，并支持 Esc / 动鼠标随时急停。",
                    granted: vm.hasAccessibilityPermission,
                    action: { vm.onRequestPermissions?(.accessibility) }
                )
                permCard(
                    icon: "mic.fill",
                    title: "麦克风",
                    desc: "开启带硬件回声消除的全双工实时语音操控。",
                    granted: vm.hasMicPermission,
                    action: { vm.onRequestPermissions?(.microphone) }
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text("若已打开开关但仍未生效，请先在系统设置中选中旧条目点「-」删除后重加，再点右侧重启。")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                Spacer()
                Button("重启生效") {
                    PermissionManager.relaunchApp()
                }
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
    }

    private var modelsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("第 2 步 · 配置 Gemini / OpenAI API Key")
                .font(.system(size: 15, weight: .semibold))
            Text("至少填写一个 API Key（支持 ⌘V 直接粘贴或点击右侧「粘贴」按钮），将仅保存在本地 brain/.env（0600 权限）。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Gemini API Key").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if vm.settingsState?.hasGeminiKey == true {
                        Text("已配置 (\(vm.settingsState?.geminiKeyHint ?? ""))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.green)
                    }
                }
                HStack(spacing: 8) {
                    SecureField("AIza...（留空则保留现有配置）", text: $geminiKey)
                        .textFieldStyle(.roundedBorder)
                    Button("粘贴") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            geminiKey = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("OpenAI API Key").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if vm.settingsState?.hasOpenaiKey == true {
                        Text("已配置 (\(vm.settingsState?.openaiKeyHint ?? ""))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.green)
                    }
                }
                HStack(spacing: 8) {
                    SecureField("sk-...（留空则保留现有配置）", text: $openaiKey)
                        .textFieldStyle(.roundedBorder)
                    Button("粘贴") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            openaiKey = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                Text("默认推理通道").font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("", selection: $chosenProvider) {
                    ForEach(AgentProvider.allCases) { p in
                        Text(p.shortName).tag(p)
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
            Text("第 3 步 · 准备就绪")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 10) {
                tipRow(icon: "command", title: "Option + Space", desc: "随时呼出或隐藏底部悬浮指令条。")
                tipRow(icon: "sparkles", title: "引导 / 后台 / 操控三模式", desc: "引导只画框教学；后台通过 AX + CGEventPostToPid 静默操作不抢鼠标；操控直接执行真实鼠键。")
                tipRow(icon: "hand.raised.fill", title: "毫秒级接管急停", desc: "执行中按 Esc 或轻晃物理鼠标即可立刻中断操作。")
            }

            HStack(spacing: 12) {
                Button(action: { vm.onTestOverlay?() }) {
                    Label("预览屏幕画框效果", systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.bordered)

                Button(action: { vm.onClearOverlay?() }) {
                    Text("清除标注")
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
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.green)
            } else {
                Button("去授权", action: action)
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
            savedBanner = "已加密保存到 brain/.env 并自动重连引擎。"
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
            existing.level = .statusBar
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 455),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Skywatch 初始化向导"
        win.titlebarAppearsTransparent = true
        win.level = .statusBar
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
