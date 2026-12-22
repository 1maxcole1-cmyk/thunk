import Foundation
import IOKit
import IOKit.hid

/// Reads the undocumented accelerometer inside Apple silicon MacBooks.
///
/// The sensor (a Bosch IMU behind Apple's Sensor Processing Unit) appears as an
/// `AppleSPUHIDDevice` on vendor usage page 0xFF00, usage 3, sending 22-byte reports with
/// x, y, z as little-endian Int32 in 16.16 fixed point at byte offsets 6, 10 and 14.
/// It stays asleep until its `AppleSPUHIDDriver` is told to report, and macOS parks it again
/// whenever the laptop sits still, so a timer keeps nudging it.
///
/// Credit: olvvier/apple-silicon-accelerometer and chipcolate/yamete documented all of this.
final class MotionSensor {

    enum StartResult {
        case started
        case noSensor
        case needsPermission
        case failed(String)
    }

    /// Sensor reports are delivered on this queue.
    let queue = DispatchQueue(label: "app.thunk.sensor", qos: .userInteractive)

    /// Called on `queue` for every report: (uptime in seconds, x, y, z in g).
    var onSample: ((Double, Double, Double, Double) -> Void)?
    /// Called on `queue` about once a second with the report rate in Hz (0 when it stalls).
    var onRate: ((Double) -> Void)?

    private var device: IOHIDDevice?
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var keepAliveTimer: DispatchSourceTimer?

    // Only touched on `queue`.
    private var lastReport = 0.0
    private var rateCount = 0
    private var rateStart = 0.0
    private var measuredRate = 0.0

    private static let vendorUsagePage = 0xFF00
    private static let accelerometerUsage = 3
    private static let reportLength = 22
    private static let notPrivileged = IOReturn(bitPattern: 0xE000_02C1)
    private static let notPermitted = IOReturn(bitPattern: 0xE000_02E2)

    var isRunning: Bool { device != nil }

    /// Whether this Mac has the sensor at all. Needs no permission.
    static var isPresent: Bool {
        guard let service = findAccelerometer() else { return false }
        IOObjectRelease(service)
        return true
    }

    /// Call on the main thread.
    func start() -> StartResult {
        if device != nil { return .started }
        guard let service = MotionSensor.findAccelerometer() else { return .noSensor }
        defer { IOObjectRelease(service) }

        // Has to happen before opening, or the device opens fine but never reports.
        MotionSensor.wakeDriver(full: true)

        guard let hid = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
            return .failed("Couldn't connect to the motion sensor.")
        }
        let result = IOHIDDeviceOpen(hid, 0)
        if result != kIOReturnSuccess {
            let granted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            if result == MotionSensor.notPrivileged || result == MotionSensor.notPermitted || !granted {
                return .needsPermission
            }
            return .failed(String(format: "The motion sensor wouldn't open (0x%08X).", UInt32(bitPattern: result)))
        }

        _ = IOHIDDeviceSetProperty(hid, "ReportInterval" as CFString, NSNumber(value: 1000))

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(hid, reportBuffer, 64, { context, _, _, _, _, report, length in
            guard let context = context else { return }
            let sensor = Unmanaged<MotionSensor>.fromOpaque(context).takeUnretainedValue()
            sensor.handleReport(report, length: length)
        }, context)

        let now = ProcessInfo.processInfo.systemUptime
        queue.sync {
            lastReport = now
            rateStart = now
            rateCount = 0
            measuredRate = 0
        }

        IOHIDDeviceSetDispatchQueue(hid, queue)
        IOHIDDeviceActivate(hid)
        device = hid
        startKeepAlive()
        return .started
    }

    /// Call on the main thread.
    func stop() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        if let hid = device {
            IOHIDDeviceCancel(hid)
            _ = IOHIDDeviceClose(hid, 0)
            device = nil
        }
    }

    // MARK: - Reports (on `queue`)

    private func handleReport(_ report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard length == MotionSensor.reportLength else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let x = Double(MotionSensor.int32(report, at: 6)) / 65536.0
        let y = Double(MotionSensor.int32(report, at: 10)) / 65536.0
        let z = Double(MotionSensor.int32(report, at: 14)) / 65536.0

        lastReport = now
        rateCount += 1
        let elapsed = now - rateStart
        if elapsed >= 1.0 {
            measuredRate = Double(rateCount) / elapsed
            rateCount = 0
            rateStart = now
            onRate?(measuredRate)
        }
        onSample?(now, x, y, z)
    }

    private static func int32(_ bytes: UnsafeMutablePointer<UInt8>, at offset: Int) -> Int32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1]) << 8
        let b2 = UInt32(bytes[offset + 2]) << 16
        let b3 = UInt32(bytes[offset + 3]) << 24
        return Int32(bitPattern: b0 | b1 | b2 | b3)
    }

    // MARK: - Keep alive

    private func startKeepAlive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.keepAlive()
        }
        timer.resume()
        keepAliveTimer = timer
    }

    /// On `queue`. When the laptop is still, macOS parks the sensor or drops it to ~100 Hz,
    /// which is too slow to see a knock. Wake it back up.
    private func keepAlive() {
        let now = ProcessInfo.processInfo.systemUptime
        let silence = now - lastReport
        if silence > 0.3 || (measuredRate > 0 && measuredRate < 400) {
            MotionSensor.wakeDriver(full: true)
            if silence > 1.5 && measuredRate != 0 {
                measuredRate = 0
                onRate?(0)
            }
        } else {
            MotionSensor.wakeDriver(full: false)
        }
    }

    // MARK: - IORegistry

    private static func findAccelerometer() -> io_service_t? {
        guard let matching = IOServiceMatching("AppleSPUHIDDevice") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { return nil }
            // Matching on usage alone isn't enough on some models; the report size settles it.
            if intProperty(service, "PrimaryUsagePage") == vendorUsagePage,
               intProperty(service, "PrimaryUsage") == accelerometerUsage,
               intProperty(service, "MaxInputReportSize") == reportLength {
                return service
            }
            IOObjectRelease(service)
        }
    }

    /// Power and report rate live on the driver, not the HID device.
    private static func wakeDriver(full: Bool) {
        guard let matching = IOServiceMatching("AppleSPUHIDDriver") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            setProperty(service, "SensorPropertyReportingState", 1)
            setProperty(service, "SensorPropertyPowerState", 1)
            if full {
                // A slow interval first pokes a parked sensor awake, then ask for full speed.
                setProperty(service, "ReportInterval", 8000)
            }
            setProperty(service, "ReportInterval", 1000)
            IOObjectRelease(service)
        }
    }

    private static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        let value = unmanaged.takeRetainedValue()
        return (value as? NSNumber)?.intValue
    }

    private static func setProperty(_ entry: io_registry_entry_t, _ key: String, _ value: Int32) {
        _ = IORegistryEntrySetCFProperty(entry, key as CFString, NSNumber(value: value))
    }
}
