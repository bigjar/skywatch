import AppKit
import SwiftUI

@main
@MainActor
final class SkywatchAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var controller: AppController?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SkywatchAppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ctrl = AppController()
        self.controller = ctrl

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "cloud.bolt.fill", accessibilityDescription: "Skywatch")
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle Command Capsule (⌥Space)", action: #selector(toggleHUD), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Preview Visual Overlay", action: #selector(previewOverlay), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Preferences…", action: #selector(openPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Setup Wizard…", action: #selector(openOnboarding), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Skywatch", action: #selector(quitApp), keyEquivalent: "q"))
        item.menu = menu
        self.statusItem = item
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }

    @objc private func toggleHUD() {
        controller?.toggleHUD()
    }

    @objc private func previewOverlay() {
        controller?.runDemoOverlay()
    }

    @objc private func openPreferences() {
        controller?.openPreferences()
    }

    @objc private func openOnboarding() {
        controller?.openOnboarding()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
