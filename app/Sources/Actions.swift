import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// Something a knock sequence can do.
enum KnockAction: String, CaseIterable {
    case nothing
    case playPause
    case nextTrack
    case previousTrack
    case mute
    case volumeUp
    case volumeDown
    case screenshotArea
    case screenshotFull
    case screenshot
    case lockScreen
    case missionControl
    case nextDesktop
    case previousDesktop
    case openApp
    case openURL
    case runShortcut
    case runCommand

    var title: String {
        switch self {
        case .nothing: return "Do nothing"
        case .playPause: return "Play / Pause"
        case .nextTrack: return "Next track"
        case .previousTrack: return "Previous track"
        case .mute: return "Mute / Unmute"
        case .volumeUp: return "Volume up"
        case .volumeDown: return "Volume down"
        case .screenshotArea: return "Screenshot: select an area"
        case .screenshotFull: return "Screenshot: whole screen"
        case .screenshot: return "Screenshot toolbar"
        case .lockScreen: return "Lock screen"
        case .missionControl: return "Mission Control"
        case .nextDesktop: return "Next desktop"
        case .previousDesktop: return "Previous desktop"
        case .openApp: return "Open an app"
        case .openURL: return "Open a website"
        case .runShortcut: return "Run a Shortcut"
        case .runCommand: return "Run a terminal command"
        }
    }

    var needsParameter: Bool {
        switch self {
        case .openApp, .openURL, .runShortcut, .runCommand: return true
        default: return false
        }
    }

    var parameterLabel: String {
        switch self {
        case .openURL: return "Website"
        case .runShortcut: return "Shortcut"
        case .runCommand: return "Command"
        default: return ""
        }
    }

    var placeholder: String {
        switch self {
        case .openURL: return "youtube.com"
        case .runShortcut: return "Name, exactly as in the Shortcuts app"
        case .runCommand: return "say knock knock"
        default: return ""
        }
    }

    /// These press keys on your behalf, which macOS only allows with Accessibility turned on.
    var needsAccessibility: Bool {
        switch self {
        case .playPause, .nextTrack, .previousTrack, .mute, .volumeUp, .volumeDown,
             .nextDesktop, .previousDesktop:
            return true
        default:
            return false
        }
    }

    /// These capture the screen, which macOS only allows with Screen Recording turned on.
    var needsScreenRecording: Bool {
        self == .screenshotArea || self == .screenshotFull
    }
}

/// Runs actions. Main thread only.
final class ActionRunner {

    static let screenRecordingMessage =
        "Thunk needs Screen Recording to take screenshots. Click Allow… next to Screen Recording below, switch Thunk on, and choose Quit & Reopen if your Mac offers it."

    /// How an action that finishes later went (screenshots): a short message, or nil when it
    /// worked. Called on the main thread.
    var onLaterResult: ((String?) -> Void)?

    private var capture: Process?

    /// Returns a short message when something goes wrong, otherwise nil.
    func run(_ action: KnockAction, parameter: String) -> String? {
        let value = parameter.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .nothing:
            return nil
        case .playPause:
            mediaKey(16)
        case .nextTrack:
            mediaKey(17)
        case .previousTrack:
            mediaKey(18)
        case .mute:
            mediaKey(7)
        case .volumeUp:
            mediaKey(0)
        case .volumeDown:
            mediaKey(1)
        case .screenshotArea:
            // Like Shift-Command-4: drag to pick an area, or press Space to pick a window.
            return screenshot(interactive: true)
        case .screenshotFull:
            // Like Shift-Command-3: the whole screen.
            return screenshot(interactive: false)
        case .screenshot:
            // The Screenshot app brings up the same toolbar as Shift-Command-5 and saves
            // wherever you normally save screenshots.
            return openFirst(["/System/Applications/Utilities/Screenshot.app"])
        case .lockScreen:
            lockScreen()
        case .missionControl:
            return openFirst(["/System/Applications/Mission Control.app",
                              "/Applications/Mission Control.app"])
        case .nextDesktop:
            return pressKey(UInt16(kVK_RightArrow), control: true)
        case .previousDesktop:
            return pressKey(UInt16(kVK_LeftArrow), control: true)
        case .openApp:
            if value.isEmpty { return "Choose an app in Thunk's settings first." }
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: value),
                                               configuration: NSWorkspace.OpenConfiguration(),
                                               completionHandler: nil)
        case .openURL:
            if value.isEmpty { return "Type a website in Thunk's settings first." }
            let text = value.contains("://") ? value : "https://" + value
            guard let url = URL(string: text) else { return "That website address doesn't look right." }
            NSWorkspace.shared.open(url)
        case .runShortcut:
            if value.isEmpty { return "Type the name of a Shortcut first." }
            return launch("/usr/bin/shortcuts", ["run", value])
        case .runCommand:
            if value.isEmpty { return "Type a command first." }
            return launch("/bin/zsh", ["-lc", value])
        }
        return nil
    }

    // MARK: - Screenshots

    /// Takes the screenshot with macOS's own screencapture tool, saved where your screenshots
    /// normally go and named the way macOS names them. Pressing Shift-Command-3 or 4 on your
    /// behalf turned out unreliable: macOS often ignores those shortcuts when an app sends them.
    private func screenshot(interactive: Bool) -> String? {
        guard Permissions.screenRecordingGranted else {
            // Shows macOS's own prompt the first time; after that it's a switch in System Settings.
            Permissions.requestScreenRecording()
            NSLog("Thunk: screenshot skipped, no Screen Recording permission")
            return ActionRunner.screenRecordingMessage
        }
        if let running = capture, running.isRunning {
            return nil   // the last one is still going, you're probably still dragging
        }

        let settings = ScreenshotSettings.current
        let fileManager = FileManager.default
        // screencapture saves into Thunk's own temporary folder first. Thunk then moves the
        // picture into place, so it can tell you if macOS won't let it save there.
        let workFolder = fileManager.temporaryDirectory
            .appendingPathComponent("Thunk-" + UUID().uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: workFolder, withIntermediateDirectories: true)
        } catch {
            return "Couldn't take a screenshot: \(error.localizedDescription)"
        }
        let errorLog = workFolder.appendingPathComponent("errors.txt")
        fileManager.createFile(atPath: errorLog.path, contents: nil)

        var arguments: [String] = []
        if interactive { arguments.append("-i") }
        if settings.noShadow { arguments.append("-o") }
        let shots: [URL]
        if settings.toClipboard {
            arguments.append("-c")
            shots = []
        } else {
            arguments += ["-t", settings.format]
            // The whole screen means one picture per display, like Shift-Command-3.
            let count = interactive ? 1 : max(1, NSScreen.screens.count)
            shots = (1...count).map { workFolder.appendingPathComponent("shot\($0).\(settings.format)") }
            arguments += shots.map { $0.path }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle(forWritingAtPath: errorLog.path) ?? FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            // Off the main thread: the first save to the Desktop can wait on a macOS prompt.
            DispatchQueue.global(qos: .userInitiated).async {
                let message = ActionRunner.finishScreenshot(shots: shots, workFolder: workFolder,
                                                            errorLog: errorLog, status: status,
                                                            interactive: interactive, settings: settings)
                DispatchQueue.main.async {
                    self?.onLaterResult?(message)
                }
            }
        }
        do {
            try process.run()
        } catch {
            try? fileManager.removeItem(at: workFolder)
            return "Couldn't take a screenshot: \(error.localizedDescription)"
        }
        capture = process
        NSLog("Thunk: screencapture %@", arguments.joined(separator: " "))
        return nil
    }

    /// Moves finished screenshots from the temporary folder to your screenshots folder.
    private static func finishScreenshot(shots: [URL], workFolder: URL, errorLog: URL, status: Int32,
                                         interactive: Bool, settings: ScreenshotSettings) -> String? {
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: workFolder) }
        let errors = ((try? String(contentsOf: errorLog, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        NSLog("Thunk: screencapture finished with status %ld %@", Int(status), errors)

        if settings.toClipboard {
            if status == 0 || interactive { return nil }
            return failure(errors)
        }
        let taken = shots.filter { fileManager.fileExists(atPath: $0.path) }
        if taken.isEmpty {
            // Pressing Escape, or holding Control to copy instead, leaves no file behind.
            return interactive ? nil : failure(errors)
        }

        let date = Date()
        var fallbackFolder: URL?
        for (index, shot) in taken.enumerated() {
            let display = index + 1
            let destination = uniqueURL(in: settings.folder, settings: settings, date: date, display: display)
            do {
                try fileManager.moveItem(at: shot, to: destination)
                NSLog("Thunk: saved %@", destination.path)
            } catch {
                // Usually macOS saying no to the Desktop folder. Keep the picture anyway.
                NSLog("Thunk: couldn't save to %@: %@", settings.folder.path, error.localizedDescription)
                let pictures = fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
                    ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
                let backup = pictures.appendingPathComponent("Screenshots", isDirectory: true)
                try? fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
                let backupDestination = uniqueURL(in: backup, settings: settings, date: date, display: display)
                guard (try? fileManager.moveItem(at: shot, to: backupDestination)) != nil else {
                    return "Couldn't save the screenshot: \(error.localizedDescription)"
                }
                fallbackFolder = backup
            }
        }
        if fallbackFolder != nil {
            let name = fileManager.displayName(atPath: settings.folder.path)
            return "Your Mac didn't let Thunk save to \(name), so the screenshot is in Pictures > Screenshots. To fix that, open System Settings > Privacy & Security > Files & Folders and switch on \(name) under Thunk."
        }
        return nil
    }

    private static func failure(_ errors: String) -> String {
        errors.isEmpty ? "The screenshot didn't work." : "The screenshot didn't work: \(errors)"
    }

    /// "Screenshot 2026-10-05 at 3.14.15 PM.png", plus " (2)" for a second display, without
    /// replacing anything already there.
    private static func uniqueURL(in folder: URL, settings: ScreenshotSettings, date: Date, display: Int) -> URL {
        var base = settings.baseName(for: date)
        if display > 1 { base += " (\(display))" }
        var candidate = folder.appendingPathComponent(base + "." + settings.format)
        var copy = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(copy).\(settings.format)")
            copy += 1
        }
        return candidate
    }

    // MARK: - Helpers

    /// Media and volume keys (NX_KEYTYPE_* codes), the same events the F-row keys send.
    private func mediaKey(_ key: Int) {
        NSLog("Thunk: media key %ld, accessibility=%ld postEvents=%ld",
              key, AXIsProcessTrusted() ? 1 : 0, CGPreflightPostEventAccess() ? 1 : 0)
        for down in [true, false] {
            if !down { usleep(30_000) }   // a real key press has a gap between down and up
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = (key << 16) | (down ? 0xA00 : 0xB00)
            let event = NSEvent.otherEvent(with: .systemDefined,
                                           location: .zero,
                                           modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: 0,
                                           context: nil,
                                           subtype: 8,
                                           data1: data1,
                                           data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private func lockScreen() {
        typealias LockFunction = @convention(c) () -> Int32
        let paths = ["/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
                     "/System/Library/PrivateFrameworks/login.framework/login"]
        for path in paths {
            if let handle = dlopen(path, RTLD_LAZY), let symbol = dlsym(handle, "SACLockScreenImmediate") {
                let lock = unsafeBitCast(symbol, to: LockFunction.self)
                _ = lock()
                return
            }
        }
        _ = pressKey(UInt16(kVK_ANSI_Q), control: true, command: true)
    }

    /// Presses a key through System Events, which recent macOS versions honor more reliably
    /// than synthesized events. Falls back to posting the event directly. Returns a message
    /// when macOS blocked Thunk from using System Events.
    private func pressKey(_ keyCode: UInt16, control: Bool = false, command: Bool = false,
                          option: Bool = false, shift: Bool = false) -> String? {
        var parts: [String] = []
        if command { parts.append("command down") }
        if control { parts.append("control down") }
        if option { parts.append("option down") }
        if shift { parts.append("shift down") }
        let modifiers = parts.isEmpty ? "" : " using {" + parts.joined(separator: ", ") + "}"
        let source = "tell application \"System Events\" to key code \(keyCode)" + modifiers

        var error: NSDictionary?
        var blocked = false
        if let script = NSAppleScript(source: source) {
            script.executeAndReturnError(&error)
            if error == nil {
                NSLog("Thunk: pressed key %ld through System Events", Int(keyCode))
                return nil
            }
            let code = (error?[NSAppleScript.errorNumber] as? Int) ?? 0
            blocked = code == -1743 || code == -1744
            NSLog("Thunk: System Events refused key %ld (error %ld), posting it directly", Int(keyCode), code)
        }

        var flags: CGEventFlags = []
        if command { flags.insert(.maskCommand) }
        if control { flags.insert(.maskControl) }
        if option { flags.insert(.maskAlternate) }
        if shift { flags.insert(.maskShift) }
        if keyCode >= 123 && keyCode <= 126 {
            // Real arrow keys carry these flags; the desktop-switch shortcut expects them.
            flags.insert(.maskSecondaryFn)
            flags.insert(.maskNumericPad)
        }
        let eventSource = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            if !down { usleep(30_000) }
            let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
        return blocked
            ? "macOS blocked Thunk from pressing keys. In System Settings > Privacy & Security > Automation, turn on System Events under Thunk."
            : nil
    }

    private func openFirst(_ paths: [String]) -> String? {
        for path in paths where FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return nil
        }
        return "Couldn't find that app on this Mac."
    }

    private func launch(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return nil
        } catch {
            return "Couldn't run it: \(error.localizedDescription)"
        }
    }
}

/// How screenshots are set up on this Mac (Shift-Command-5, then Options), so Thunk's
/// screenshots land in the same folder with the same kind of name.
struct ScreenshotSettings {
    let folder: URL
    let format: String
    let prefix: String
    let toClipboard: Bool
    let noShadow: Bool

    static var current: ScreenshotSettings {
        let domain = "com.apple.screencapture" as CFString
        func value(_ key: String) -> Any? {
            CFPreferencesCopyAppValue(key as CFString, domain)
        }
        let fileManager = FileManager.default

        var folder = fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
        if let location = value("location") as? String, !location.isEmpty {
            let path = (location as NSString).expandingTildeInPath
            var isFolder: ObjCBool = false
            if fileManager.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
                folder = URL(fileURLWithPath: path, isDirectory: true)
            }
        }

        var format = ((value("type") as? String) ?? "png").lowercased()
        if !["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "pdf", "bmp"].contains(format) {
            format = "png"
        }

        var prefix = ((value("name") as? String) ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix.isEmpty { prefix = "Screenshot" }

        let toClipboard = (value("target") as? String) == "clipboard"
        let noShadow = (value("disable-shadow") as? NSNumber)?.boolValue ?? false
        return ScreenshotSettings(folder: folder, format: format, prefix: prefix,
                                  toClipboard: toClipboard, noShadow: noShadow)
    }

    /// "Screenshot 2026-10-05 at 3.14.15 PM", the way macOS names them.
    func baseName(for date: Date) -> String {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let time = DateFormatter()
        time.locale = Locale.current
        let clock = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale.current) ?? "h a"
        time.dateFormat = clock.contains("a") ? "h.mm.ss a" : "HH.mm.ss"
        return "\(prefix) \(day.string(from: date)) at \(time.string(from: date))"
    }
}
