import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                header
                if let notice = model.notice {
                    NoticeView(notice: notice, model: model)
                }
            }

            Section(header: Text("Knocks")) {
                SlotRow(title: "Single knock", action: $model.singleAction, parameter: $model.singleParameter)
                SlotRow(title: "Double knock", action: $model.doubleAction, parameter: $model.doubleParameter)
                SlotRow(title: "Triple knock", action: $model.tripleAction, parameter: $model.tripleParameter)
                Text("Knock on the palm rest, or on the desk right next to your MacBook.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Text("Edges")) {
                Toggle("Knocks on the left and right edges", isOn: $model.edgeKnocks)
                if model.edgeKnocks {
                    SlotRow(title: "Left edge", action: $model.leftEdgeAction, parameter: $model.leftEdgeParameter)
                    SlotRow(title: "Right edge", action: $model.rightEdgeAction, parameter: $model.rightEdgeParameter)
                    TeachRow(model: model)
                }
            }

            Section(header: Text("Sensitivity")) {
                HStack(spacing: 10) {
                    Text("Hard knocks").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $model.sensitivity, in: 0...1)
                    Text("Light taps").font(.caption).foregroundStyle(.secondary)
                }
                KnockMeter(level: model.meterLevel, threshold: model.meterThreshold)
                HStack {
                    Text(model.lastPulseText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "Triggers at %.3f g", model.meterThreshold))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !model.lastKnockText.isEmpty {
                    Text(model.lastKnockText).font(.callout).bold()
                }
                if let message = model.actionMessage {
                    Text(message).font(.caption).foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section(header: Text("Options")) {
                Toggle("Ignore knocks while typing or clicking", isOn: $model.ignoreWhileTyping)
                Toggle("Play a sound on each knock", isOn: $model.playSound)
                Toggle("Open Thunk at login", isOn: $model.launchAtLogin)
                if let message = model.loginItemMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(header: Text("Permissions")) {
                PermissionRow(title: "Input Monitoring",
                              detail: "Lets Thunk read the motion sensor.",
                              granted: model.inputMonitoringGranted || model.sensorWorking,
                              action: { model.openInputMonitoring() })
                if model.usesKeyPresses || model.accessibilityGranted {
                    PermissionRow(title: "Accessibility",
                                  detail: "Lets knocks press keys like Play/Pause.",
                                  granted: model.accessibilityGranted,
                                  action: { model.openAccessibility() })
                }
                if model.usesScreenshots || model.screenRecordingGranted {
                    PermissionRow(title: "Screen Recording",
                                  detail: "Lets knocks take screenshots.",
                                  granted: model.screenRecordingGranted,
                                  action: { model.openScreenRecording() })
                }
                HStack(alignment: .top, spacing: 10) {
                    Text("Switched on but still not working? Restart Thunk. If that doesn't do it, select Thunk in that list, remove it with the minus button, then add it again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Restart Thunk") { model.relaunch() }
                }
            }

            Section {
                HStack {
                    Text("Thunk \(model.version)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Quit Thunk") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 780)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("Thunk").font(.title2).bold()
                Text(model.statusText).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Enabled", isOn: $model.enabled)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }
}

private struct TeachRow: View {
    @ObservedObject var model: AppModel

    private var teachButtonTitle: String {
        model.edgesTaught ? "Teach Again" : "Teach Thunk Your Knocks"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.teachText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.isTeaching {
                    Button("Cancel") { model.cancelTeaching() }
                } else {
                    Button(teachButtonTitle) { model.startTeaching() }
                }
            }
        }
    }
}

private struct NoticeView: View {
    let notice: Notice
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.orange)
                Text(notice.message)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if notice.showOpenSettings || notice.showRestart {
                HStack {
                    if notice.showOpenSettings {
                        Button("Open System Settings") { model.openInputMonitoring() }
                    }
                    if notice.showRestart {
                        Button("Restart Thunk") { model.relaunch() }
                    }
                }
            }
        }
    }
}

private struct SlotRow: View {
    let title: String
    @Binding var action: KnockAction
    @Binding var parameter: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(title, selection: $action) {
                ForEach(KnockAction.allCases, id: \.self) { item in
                    Text(item.title).tag(item)
                }
            }
            if action == .openApp {
                HStack {
                    Text(appName).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose App…") {
                        if let path = chooseApp() { parameter = path }
                    }
                }
            } else if action.needsParameter {
                TextField(action.parameterLabel, text: $parameter, prompt: Text(action.placeholder))
            }
        }
    }

    private var appName: String {
        parameter.isEmpty ? "No app chosen" : FileManager.default.displayName(atPath: parameter)
    }

    private func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [UTType.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("On").foregroundStyle(.secondary)
            } else {
                Button("Allow…", action: action)
            }
        }
    }
}

/// Live strength of the latest bump, with a tick where knocks start counting.
private struct KnockMeter: View {
    let level: Double
    let threshold: Double

    /// Square-root scale so light taps are visible next to hard knocks.
    private func position(_ value: Double) -> CGFloat {
        CGFloat(min(1.0, (max(0.0, value) / 0.2).squareRoot()))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.15))
                Capsule()
                    .fill(level >= threshold ? Color.accentColor : Color.secondary.opacity(0.45))
                    .frame(width: max(8, geometry.size.width * position(level)))
                Rectangle()
                    .fill(Color.primary.opacity(0.7))
                    .frame(width: 2)
                    .offset(x: geometry.size.width * position(threshold) - 1)
            }
        }
        .frame(height: 14)
    }
}
