import AppKit
import Combine
import CoreGraphics
import ServiceManagement

enum SensorStatus: Equatable {
    case starting
    case listening
    case paused
    case noSensor
    case needsPermission
    case noData
    case needsRestart
    case failed(String)
}

struct Notice {
    let message: String
    let showOpenSettings: Bool
    let showRestart: Bool
}

struct KnockSlot {
    let action: KnockAction
    let parameter: String
}

/// Where "teach Thunk your knocks" is up to.
enum TeachState: Equatable {
    case idle
    case palm(Int)
    case left(Int)
    case right(Int)
    case finished(reliable: Bool)
}

/// Settings, sensor wiring and live state. Lives on the main thread; the sensor and
/// detector run on the sensor queue and report back here.
final class AppModel: ObservableObject {

    // MARK: Saved settings

    @Published var enabled = true {
        didSet {
            guard !loading else { return }
            save()
            if enabled { start() } else { stop() }
        }
    }
    @Published var sensitivity = 0.6 { didSet { settingsChanged() } }
    @Published var singleAction = KnockAction.nothing { didSet { settingsChanged() } }
    @Published var doubleAction = KnockAction.playPause { didSet { settingsChanged() } }
    @Published var tripleAction = KnockAction.missionControl { didSet { settingsChanged() } }
    @Published var singleParameter = "" { didSet { settingsChanged() } }
    /// When on, knocks on the left and right edges of the laptop get their own actions.
    @Published var edgeKnocks = false { didSet { settingsChanged() } }
    @Published var leftEdgeAction = KnockAction.nothing { didSet { settingsChanged() } }
    @Published var leftEdgeParameter = "" { didSet { settingsChanged() } }
    @Published var rightEdgeAction = KnockAction.nothing { didSet { settingsChanged() } }
    @Published var rightEdgeParameter = "" { didSet { settingsChanged() } }
    @Published var doubleParameter = "" { didSet { settingsChanged() } }
    @Published var tripleParameter = "" { didSet { settingsChanged() } }
    @Published var ignoreWhileTyping = true { didSet { settingsChanged() } }
    @Published var playSound = false { didSet { settingsChanged() } }
    @Published var launchAtLogin = false {
        didSet {
            guard !loading, !syncingLoginItem else { return }
            updateLoginItem()
        }
    }

    // MARK: Live state

    @Published private(set) var status = SensorStatus.starting
    @Published private(set) var sampleRate = 0.0
    @Published private(set) var meterLevel = 0.0
    @Published private(set) var meterThreshold = 0.0256
    @Published private(set) var lastPulseText = "Knock on your MacBook to test it."
    @Published private(set) var lastKnockText = ""
    @Published private(set) var actionMessage: String?
    @Published private(set) var loginItemMessage: String?
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var teachState = TeachState.idle
    @Published private(set) var edgesTaught = false

    var settingsVisible = false {
        didSet { pushSettingsToDetector() }
    }

    let isFirstLaunch: Bool

    /// Called on the main thread.
    var onStatusChange: (() -> Void)?
    var onKnock: ((Int) -> Void)?
    /// A knock couldn't do its job and the settings window is closed, so it should open.
    var onNeedsAttention: (() -> Void)?

    // MARK: Private

    private let sensor = MotionSensor()
    private let detector = KnockDetector()
    private let runner = ActionRunner()
    private var loading = true
    private var syncingLoginItem = false
    private var pollTimer: Timer?
    private var startedAt = Date.distantPast
    private var askedForInputMonitoring = false
    private var askedForAccessibility = false
    private var openedSettingsForProblem = false
    private var reopenedSensor = false
    private var edgeModel: EdgeModel?
    private var palmExamples: [[Double]] = []
    private var leftExamples: [[Double]] = []
    private var rightExamples: [[Double]] = []

    // Only touched on the sensor queue.
    private var typingGuardOnQueue = true
    private var meterOnQueue = false
    private var lastMeterPush = 0.0

    private enum Key {
        static let hasLaunched = "hasLaunched"
        static let enabled = "enabled"
        static let sensitivity = "sensitivity"
        static let singleAction = "singleAction"
        static let doubleAction = "doubleAction"
        static let tripleAction = "tripleAction"
        static let singleParameter = "singleParameter"
        static let edgeKnocks = "edgeKnocks"
        static let leftEdgeAction = "leftEdgeAction"
        static let leftEdgeParameter = "leftEdgeParameter"
        static let rightEdgeAction = "rightEdgeAction"
        static let rightEdgeParameter = "rightEdgeParameter"
        static let edgeModel = "edgeModel"
        static let doubleParameter = "doubleParameter"
        static let tripleParameter = "tripleParameter"
        static let ignoreWhileTyping = "ignoreWhileTyping"
        static let playSound = "playSound"
    }

    init() {
        let defaults = UserDefaults.standard
        isFirstLaunch = !defaults.bool(forKey: Key.hasLaunched)

        if defaults.object(forKey: Key.enabled) != nil {
            enabled = defaults.bool(forKey: Key.enabled)
        }
        if defaults.object(forKey: Key.sensitivity) != nil {
            sensitivity = defaults.double(forKey: Key.sensitivity)
        }
        singleAction = KnockAction(rawValue: defaults.string(forKey: Key.singleAction) ?? "") ?? KnockAction.nothing
        doubleAction = KnockAction(rawValue: defaults.string(forKey: Key.doubleAction) ?? "") ?? KnockAction.playPause
        tripleAction = KnockAction(rawValue: defaults.string(forKey: Key.tripleAction) ?? "") ?? KnockAction.missionControl
        singleParameter = defaults.string(forKey: Key.singleParameter) ?? ""
        edgeKnocks = defaults.bool(forKey: Key.edgeKnocks)
        leftEdgeAction = KnockAction(rawValue: defaults.string(forKey: Key.leftEdgeAction) ?? "") ?? KnockAction.nothing
        leftEdgeParameter = defaults.string(forKey: Key.leftEdgeParameter) ?? ""
        rightEdgeAction = KnockAction(rawValue: defaults.string(forKey: Key.rightEdgeAction) ?? "") ?? KnockAction.nothing
        rightEdgeParameter = defaults.string(forKey: Key.rightEdgeParameter) ?? ""
        if let stored = defaults.array(forKey: Key.edgeModel) as? [Double] {
            edgeModel = EdgeModel(stored: stored)
        }
        edgesTaught = edgeModel != nil
        doubleParameter = defaults.string(forKey: Key.doubleParameter) ?? ""
        tripleParameter = defaults.string(forKey: Key.tripleParameter) ?? ""
        if defaults.object(forKey: Key.ignoreWhileTyping) != nil {
            ignoreWhileTyping = defaults.bool(forKey: Key.ignoreWhileTyping)
        }
        playSound = defaults.bool(forKey: Key.playSound)
        let loginStatus = SMAppService.mainApp.status
        launchAtLogin = loginStatus == .enabled || loginStatus == .requiresApproval
        defaults.set(true, forKey: Key.hasLaunched)

        sensor.onSample = { [weak self] time, x, y, z in
            self?.handleSample(time, x, y, z)
        }
        sensor.onRate = { [weak self] rate in
            DispatchQueue.main.async { self?.rateChanged(rate) }
        }
        detector.onKnocks = { [weak self] count, _ in
            DispatchQueue.main.async { self?.handleKnocks(count) }
        }
        detector.onEdge = { [weak self] side, _ in
            DispatchQueue.main.async { self?.handleEdge(side) }
        }
        detector.onPulse = { [weak self] peak, accepted, reason, feature in
            self?.handlePulse(peak, accepted: accepted, reason: reason, feature: feature)
        }
        detector.isSuppressed = { [weak self] in
            self?.recentlyTypedOrClicked() ?? false
        }
        runner.onLaterResult = { [weak self] message in
            self?.show(message)
        }

        loading = false
        pushSettingsToDetector()
    }

    // MARK: - Sensor lifecycle

    func start() {
        guard enabled else {
            setStatus(.paused)
            return
        }
        switch sensor.start() {
        case .started:
            startedAt = Date()
            sampleRate = 0
            setStatus(.listening)
        case .noSensor:
            setStatus(.noSensor)
        case .needsPermission:
            setStatus(.needsPermission)
            askForInputMonitoring()
        case .failed(let message):
            setStatus(.failed(message))
        }
        startPolling()
    }

    func stop() {
        sensor.stop()
        let detector = self.detector
        sensor.queue.async { detector.reset() }
        sampleRate = 0
        meterLevel = 0
        setStatus(.paused)
    }

    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    func openInputMonitoring() {
        Permissions.requestInputMonitoring()
        Permissions.openInputMonitoringSettings()
    }

    func openAccessibility() {
        Permissions.requestAccessibility()
        Permissions.openAccessibilitySettings()
    }

    func openScreenRecording() {
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
    }

    /// The actions knocks can set off right now.
    private var activeActions: [KnockAction] {
        var actions = [singleAction, doubleAction, tripleAction]
        if edgeKnocks { actions += [leftEdgeAction, rightEdgeAction] }
        return actions
    }

    /// Some knock takes a screenshot, so the settings show the Screen Recording switch.
    var usesScreenshots: Bool {
        activeActions.contains { $0.needsScreenRecording }
    }

    /// Some knock presses keys, so the settings show the Accessibility switch.
    var usesKeyPresses: Bool {
        activeActions.contains { $0.needsAccessibility }
    }

    // MARK: - Display text

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// The sensor is open and data is flowing. On some Macs that works before Input Monitoring
    /// is ever switched on, so the settings window shouldn't nag about it.
    var sensorWorking: Bool {
        status == .listening && sampleRate > 0
    }

    var statusText: String {
        switch status {
        case .starting: return "Starting…"
        case .listening: return "Listening for knocks"
        case .paused: return "Paused"
        case .noSensor: return "No knock sensor on this Mac"
        case .needsPermission: return "Needs Input Monitoring"
        case .noData: return "Sensor isn't sending data"
        case .needsRestart: return "Restart Thunk to finish setup"
        case .failed: return "Something went wrong"
        }
    }

    var notice: Notice? {
        switch status {
        case .needsPermission:
            return Notice(message: "Thunk needs Input Monitoring to read the motion sensor. In System Settings, go to Privacy & Security > Input Monitoring and turn on Thunk.",
                          showOpenSettings: true, showRestart: false)
        case .noData:
            return Notice(message: "The motion sensor isn't sending anything yet. Make sure Thunk is turned on under Privacy & Security > Input Monitoring, then restart Thunk.",
                          showOpenSettings: true, showRestart: true)
        case .needsRestart:
            return Notice(message: "Almost there. Restart Thunk so the new permission kicks in.",
                          showOpenSettings: false, showRestart: true)
        case .noSensor:
            return Notice(message: "This Mac doesn't have the motion sensor Thunk listens to. It's in MacBooks with an M2 chip or newer, plus the M1 Pro and M1 Max.",
                          showOpenSettings: false, showRestart: false)
        case .failed(let message):
            return Notice(message: message, showOpenSettings: false, showRestart: true)
        default:
            return nil
        }
    }

    static func knockName(_ count: Int) -> String {
        switch count {
        case 1: return "Single knock"
        case 2: return "Double knock"
        case 3: return "Triple knock"
        default: return "\(count) knocks"
        }
    }

    func slot(for count: Int) -> KnockSlot {
        switch count {
        case 1: return KnockSlot(action: singleAction, parameter: singleParameter)
        case 2: return KnockSlot(action: doubleAction, parameter: doubleParameter)
        default: return KnockSlot(action: tripleAction, parameter: tripleParameter)
        }
    }

    func edgeSlot(for side: KnockSide) -> KnockSlot {
        side == .left
            ? KnockSlot(action: leftEdgeAction, parameter: leftEdgeParameter)
            : KnockSlot(action: rightEdgeAction, parameter: rightEdgeParameter)
    }

    // MARK: - Teaching palm rest and edges

    var teachText: String {
        let needed = EdgeModel.examplesPerKind
        switch teachState {
        case .idle:
            return edgesTaught
                ? "Thunk knows your edge knocks."
                : "Thunk needs a few example knocks before edge knocks work."
        case .palm(let done):
            return "Knock \(needed) times on the palm rest, like a normal knock, with a short pause between knocks. (\(done) of \(needed))"
        case .left(let done):
            return "Now knock \(needed) times on the LEFT EDGE of your MacBook. (\(done) of \(needed))"
        case .right(let done):
            return "Now knock \(needed) times on the RIGHT EDGE. (\(done) of \(needed))"
        case .finished(let reliable):
            return reliable
                ? "Got it. Knock on each edge to try it."
                : "Saved, but some of those knocks looked alike, so it may mix them up. Knock a little harder on the edges and teach it again."
        }
    }

    var isTeaching: Bool {
        switch teachState {
        case .palm, .left, .right: return true
        default: return false
        }
    }

    func startTeaching() {
        palmExamples.removeAll()
        leftExamples.removeAll()
        rightExamples.removeAll()
        teachState = .palm(0)
        pushSettingsToDetector()
    }

    func cancelTeaching() {
        teachState = .idle
        pushSettingsToDetector()
    }

    /// Closing the settings window stops teaching, since its prompts are only shown there.
    func cancelTeachingIfNeeded() {
        if isTeaching { cancelTeaching() }
    }

    /// Called on the main thread for every knock-like spike while teaching.
    private func learn(_ feature: KnockFeature) {
        let needed = EdgeModel.examplesPerKind
        switch teachState {
        case .palm:
            palmExamples.append(feature.moments)
            teachState = palmExamples.count >= needed ? .left(0) : .palm(palmExamples.count)
        case .left:
            leftExamples.append(feature.moments)
            teachState = leftExamples.count >= needed ? .right(0) : .left(leftExamples.count)
        case .right:
            rightExamples.append(feature.moments)
            if rightExamples.count >= needed {
                finishTeaching()
            } else {
                teachState = .right(rightExamples.count)
            }
        default:
            break
        }
    }

    private func finishTeaching() {
        let model = EdgeModel.train(palm: palmExamples, left: leftExamples, right: rightExamples)
        edgeModel = model
        edgesTaught = true
        UserDefaults.standard.set(model.stored, forKey: Key.edgeModel)
        // Reliable if every example lands where it was knocked.
        let reliable = palmExamples.allSatisfy { model.edgeSide(of: KnockFeature(moments: $0)) == nil }
            && leftExamples.allSatisfy { model.edgeSide(of: KnockFeature(moments: $0)) == .left }
            && rightExamples.allSatisfy { model.edgeSide(of: KnockFeature(moments: $0)) == .right }
        teachState = .finished(reliable: reliable)
        pushSettingsToDetector()
    }

    // MARK: - Knocks (main thread)

    private func handleKnocks(_ count: Int) {
        onKnock?(count)
        if isTeaching { return }
        perform(slot(for: count), name: AppModel.knockName(count))
    }

    private func handleEdge(_ side: KnockSide) {
        onKnock?(1)
        if isTeaching { return }
        perform(edgeSlot(for: side), name: side == .left ? "Left edge" : "Right edge")
    }

    private func perform(_ slot: KnockSlot, name: String) {
        if playSound {
            NSSound(named: "Tink")?.play()
            // The speaker shakes the chassis too; don't hear our own sound as a knock.
            let until = ProcessInfo.processInfo.systemUptime + 0.3
            let detector = self.detector
            sensor.queue.async { detector.suppress(until: until) }
        }
        if slot.action == .nothing {
            lastKnockText = "\(name): nothing set"
            return
        }
        lastKnockText = "\(name): \(slot.action.title)"
        NSLog("Thunk: %@ -> %@", name, slot.action.rawValue)

        if slot.action.needsAccessibility && !Permissions.accessibilityGranted {
            if !askedForAccessibility {
                askedForAccessibility = true
                Permissions.requestAccessibility()
            }
            show("Turn on Accessibility for Thunk so knocks can press keys for you. If it's already on, remove Thunk from the list with the minus button and add it back.")
            return
        }
        show(runner.run(slot.action, parameter: slot.parameter))
    }

    /// Shows what went wrong under the meter, or clears it when the knock worked. If the
    /// settings window is closed, opens it once so the problem doesn't go unnoticed.
    private func show(_ message: String?) {
        actionMessage = message
        guard message != nil, !settingsVisible, !openedSettingsForProblem else { return }
        openedSettingsForProblem = true
        onNeedsAttention?()
    }

    // MARK: - Sensor queue

    private func handleSample(_ time: Double, _ x: Double, _ y: Double, _ z: Double) {
        detector.process(time: time, x: x, y: y, z: z)
        if meterOnQueue && time - lastMeterPush >= 0.05 {
            lastMeterPush = time
            let level = detector.level
            let threshold = detector.threshold
            DispatchQueue.main.async { [weak self] in
                self?.meterLevel = level
                self?.meterThreshold = threshold
            }
        }
    }

    private func handlePulse(_ peak: Double, accepted: Bool, reason: String, feature: KnockFeature) {
        guard meterOnQueue else { return }
        // While teaching, any real knock counts, even if it came too fast to trigger an action.
        // Typing and trackpad clicks never count.
        if accepted || reason == "too many" || reason == "paused" {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isTeaching else { return }
                self.learn(feature)
            }
        }
        let strength = String(format: "%.3f g", peak)
        let text: String
        if accepted {
            text = "Knock: \(strength)"
        } else if reason == "typing" {
            text = "Ignored \(strength), you were typing or clicking"
        } else if reason == "motion" {
            text = "Ignored, the laptop moved"
        } else if reason == "too many" {
            text = "Ignored, too many bumps in a row"
        } else {
            text = "Ignored \(strength)"
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if accepted && self.edgeKnocks && !self.isTeaching, let model = self.edgeModel {
                switch model.edgeSide(of: feature) {
                case .left?: self.lastPulseText = text + ", left edge"
                case .right?: self.lastPulseText = text + ", right edge"
                case nil: self.lastPulseText = text + ", palm rest"
                }
            } else {
                self.lastPulseText = text
            }
        }
    }

    /// Typing and trackpad clicks (the haptic click especially) shake the chassis.
    /// Reading the last event times needs no permission.
    private func recentlyTypedOrClicked() -> Bool {
        guard typingGuardOnQueue else { return false }
        let eventTypes: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .leftMouseUp,
                                         .rightMouseDown, .otherMouseDown]
        for eventType in eventTypes {
            if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: eventType) < 0.35 {
                return true
            }
        }
        return false
    }

    // MARK: - Status and polling (main thread)

    private func setStatus(_ newStatus: SensorStatus) {
        guard newStatus != status else { return }
        status = newStatus
        onStatusChange?()
    }

    private func rateChanged(_ rate: Double) {
        sampleRate = rate
        if rate > 0 {
            reopenedSensor = false
            if status == .noData { setStatus(.listening) }
        }
    }

    private func askForInputMonitoring() {
        guard !askedForInputMonitoring else { return }
        askedForInputMonitoring = true
        Permissions.requestInputMonitoring()
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.poll()
        }
        poll()
    }

    private func poll() {
        let accessibility = Permissions.accessibilityGranted
        if accessibility != accessibilityGranted { accessibilityGranted = accessibility }
        let inputMonitoring = Permissions.inputMonitoringGranted
        if inputMonitoring != inputMonitoringGranted {
            inputMonitoringGranted = inputMonitoring
            if inputMonitoring { reopenedSensor = false }   // worth another try with the new permission
        }
        let screenRecording = Permissions.screenRecordingGranted
        if screenRecording != screenRecordingGranted {
            screenRecordingGranted = screenRecording
            if screenRecording && actionMessage == ActionRunner.screenRecordingMessage {
                actionMessage = nil
            }
        }

        switch status {
        case .needsPermission:
            if inputMonitoring {
                // Permission just came through. Some macOS versions only apply it after a relaunch.
                sensor.stop()
                if case .started = sensor.start() {
                    startedAt = Date()
                    setStatus(.listening)
                } else {
                    setStatus(.needsRestart)
                }
            }
        case .listening, .noData:
            if sampleRate == 0 && Date().timeIntervalSince(startedAt) > 4 {
                var reopened = false
                if !reopenedSensor {
                    // Reopen once (helps after sleep, or right after permission was granted).
                    reopenedSensor = true
                    sensor.stop()
                    if case .started = sensor.start() {
                        startedAt = Date()
                        reopened = true
                    }
                }
                if !reopened {
                    setStatus(.noData)
                    if !inputMonitoring { askForInputMonitoring() }
                }
            }
        default:
            break
        }

        let loginStatus = SMAppService.mainApp.status
        let loginOn = loginStatus == .enabled || loginStatus == .requiresApproval
        if loginOn != launchAtLogin {
            syncingLoginItem = true
            launchAtLogin = loginOn
            syncingLoginItem = false
        }
    }

    // MARK: - Settings

    private func settingsChanged() {
        guard !loading else { return }
        save()
        pushSettingsToDetector()
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(sensitivity, forKey: Key.sensitivity)
        defaults.set(singleAction.rawValue, forKey: Key.singleAction)
        defaults.set(doubleAction.rawValue, forKey: Key.doubleAction)
        defaults.set(tripleAction.rawValue, forKey: Key.tripleAction)
        defaults.set(singleParameter, forKey: Key.singleParameter)
        defaults.set(edgeKnocks, forKey: Key.edgeKnocks)
        defaults.set(leftEdgeAction.rawValue, forKey: Key.leftEdgeAction)
        defaults.set(leftEdgeParameter, forKey: Key.leftEdgeParameter)
        defaults.set(rightEdgeAction.rawValue, forKey: Key.rightEdgeAction)
        defaults.set(rightEdgeParameter, forKey: Key.rightEdgeParameter)
        defaults.set(doubleParameter, forKey: Key.doubleParameter)
        defaults.set(tripleParameter, forKey: Key.tripleParameter)
        defaults.set(ignoreWhileTyping, forKey: Key.ignoreWhileTyping)
        defaults.set(playSound, forKey: Key.playSound)
    }

    private func pushSettingsToDetector() {
        guard !loading else { return }
        let sensitivity = self.sensitivity
        let maxCount: Int
        if tripleAction != .nothing {
            maxCount = 3
        } else if doubleAction != .nothing {
            maxCount = 2
        } else if singleAction != .nothing {
            maxCount = 1
        } else {
            maxCount = 3
        }
        let typingGuard = ignoreWhileTyping
        let meter = settingsVisible || isTeaching
        // Edge knocks only once they've been taught, and never while teaching.
        let liveEdgeModel = (edgeKnocks && !isTeaching) ? edgeModel : nil
        let detector = self.detector
        sensor.queue.async { [weak self] in
            detector.sensitivity = sensitivity
            detector.maxCount = maxCount
            detector.edgeModel = liveEdgeModel
            self?.typingGuardOnQueue = typingGuard
            self?.meterOnQueue = meter
        }
    }

    private func updateLoginItem() {
        let service = SMAppService.mainApp
        do {
            if launchAtLogin {
                if service.status != .enabled { try service.register() }
            } else {
                if service.status != .notRegistered { try service.unregister() }
            }
            loginItemMessage = service.status == .requiresApproval
                ? "Approve Thunk in System Settings > General > Login Items."
                : nil
        } catch {
            loginItemMessage = "Couldn't change the login item: \(error.localizedDescription)"
            let current = service.status
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.syncingLoginItem = true
                self.launchAtLogin = current == .enabled || current == .requiresApproval
                self.syncingLoginItem = false
            }
        }
    }
}
