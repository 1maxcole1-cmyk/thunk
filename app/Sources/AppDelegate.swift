import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {

    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var flashToken = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item

        model.onStatusChange = { [weak self] in
            self?.refreshIcon(flash: false)
        }
        model.onKnock = { [weak self] _ in
            self?.flashIcon()
        }
        model.onNeedsAttention = { [weak self] in
            self?.showSettings()
        }
        refreshIcon(flash: false)
        model.start()

        if model.isFirstLaunch || model.notice != nil {
            showSettings()
        }
    }

    /// Opening Thunk again from Finder or Spotlight shows the settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    // MARK: - Menu bar

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(infoItem(model.statusText))
        if !model.lastKnockText.isEmpty {
            menu.addItem(infoItem("Last: " + model.lastKnockText))
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(commandItem(model.enabled ? "Pause Thunk" : "Resume Thunk", #selector(toggleEnabled), ""))
        menu.addItem(commandItem("Settings…", #selector(openSettings), ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(commandItem("Quit Thunk", #selector(quit), "q"))
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func commandItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleEnabled() {
        model.enabled.toggle()
    }

    @objc private func openSettings() {
        showSettings()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func refreshIcon(flash: Bool) {
        guard let button = statusItem?.button else { return }
        let image: NSImage
        if flash {
            image = AppDelegate.rippleIcon(rings: 2, alpha: 1)
        } else {
            switch model.status {
            case .listening, .starting:
                image = AppDelegate.rippleIcon(rings: 1, alpha: 1)
            case .paused:
                image = AppDelegate.rippleIcon(rings: 1, alpha: 0.4)
            default:
                image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Thunk needs attention")
                    ?? AppDelegate.rippleIcon(rings: 0, alpha: 1)
            }
        }
        image.isTemplate = true
        button.image = image
        button.toolTip = "Thunk: " + model.statusText
    }

    /// The menu bar mark, matching the app icon: a dot with ripple rings. Drawn as a template
    /// image so it follows light and dark menu bars.
    private static func rippleIcon(rings: Int, alpha: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.black.withAlphaComponent(alpha).set()
            let center = NSPoint(x: rect.midX, y: rect.midY)
            NSBezierPath(ovalIn: NSRect(x: center.x - 2.6, y: center.y - 2.6, width: 5.2, height: 5.2)).fill()
            for index in 0..<rings {
                let radius = 5.6 + CGFloat(index) * 2.9
                let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                       width: radius * 2, height: radius * 2))
                ring.lineWidth = index == 0 ? 1.7 : 1.3
                ring.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Add a second ripple ring for a moment on every detected knock.
    private func flashIcon() {
        refreshIcon(flash: true)
        flashToken += 1
        let token = flashToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self, self.flashToken == token else { return }
            self.refreshIcon(flash: false)
        }
    }

    // MARK: - Settings window

    private func showSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Thunk"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        model.settingsVisible = true
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelTeachingIfNeeded()
        model.settingsVisible = false
    }
}
