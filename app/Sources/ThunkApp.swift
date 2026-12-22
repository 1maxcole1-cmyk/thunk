import AppKit

/// Thunk: knock on your MacBook to run actions.
/// Menu bar only (LSUIElement), so there's no Dock icon and no main window.
@main
enum ThunkApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // NSApplication only holds its delegate weakly.
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
