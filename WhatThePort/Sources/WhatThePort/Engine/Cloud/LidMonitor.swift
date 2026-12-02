import AppKit
import CoreGraphics
import IOKit
import IOKit.hid
import IOKit.pwr_mgt

/// Notices the lid closing and opening.
///
/// - The lid angle sensor (16-inch MacBook Pro from 2019 and most Apple
///   silicon MacBooks) gives a head start: the hand-over begins as the lid
///   passes 45°, before macOS starts to sleep.
/// - On every Mac, macOS announces sleep. If the lid is shut, the hand-over
///   runs then, and sleep waits for it (macOS allows up to 30 seconds).
/// - Waking, or the lid rising past 60°, brings the work back.
///
/// Closing the lid with an external display attached doesn't sleep the Mac,
/// so nothing moves then.
@MainActor
final class LidMonitor {
    var onClosing: (() -> Void)?
    /// Called as macOS prepares to sleep with the lid shut. Call the
    /// completion when it's safe to sleep.
    var onSleep: ((@escaping () -> Void) -> Void)?
    var onOpened: (() -> Void)?

    private var rootPort: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var notifyPort: IONotificationPortRef?
    private var angleSensor: LidAngleSensor?
    private var angleTimer: Timer?
    private var lastAngle: Int?
    private var wakeObserver: NSObjectProtocol?

    static let closingAngle = 45
    static let openAngle = 60

    var hasAngleSensor: Bool { angleSensor != nil }

    func start(useAngle: Bool) {
        stop()
        registerForSleep()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onOpened?() }
        }
        if useAngle, let sensor = LidAngleSensor() {
            angleSensor = sensor
            angleTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.readAngle() }
            }
        }
    }

    func stop() {
        angleTimer?.invalidate()
        angleTimer = nil
        angleSensor = nil
        lastAngle = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if notifier != 0 {
            IODeregisterForSystemPower(&notifier)
            notifier = 0
        }
        if let notifyPort {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
            IONotificationPortDestroy(notifyPort)
        }
        notifyPort = nil
        if rootPort != 0 { IOServiceClose(rootPort) }
        rootPort = 0
    }

    private func readAngle() {
        guard let angle = angleSensor?.angle() else { return }
        defer { lastAngle = angle }
        guard let previous = lastAngle else { return }
        if previous >= Self.closingAngle, angle < Self.closingAngle, !Self.hasExternalDisplay {
            onClosing?()
        } else if previous <= Self.openAngle, angle > Self.openAngle {
            onOpened?()
        }
    }

    // MARK: - Sleep

    private func registerForSleep() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(context, &notifyPort, { context, _, messageType, argument in
            guard let context else { return }
            let monitor = Unmanaged<LidMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.handlePower(messageType, argument: argument) }
        }, &notifier)
        if let notifyPort {
            CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
        }
    }

    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280

    private func handlePower(_ message: UInt32, argument: UnsafeMutableRawPointer?) {
        let token = Int(bitPattern: argument)
        switch message {
        case Self.canSystemSleep:
            IOAllowPowerChange(rootPort, token)
        case Self.systemWillSleep:
            guard Self.isLidClosed, let onSleep else {
                IOAllowPowerChange(rootPort, token)
                return
            }
            var allowed = false
            let allow = { [weak self] in
                guard !allowed, let self else { return }
                allowed = true
                IOAllowPowerChange(self.rootPort, token)
            }
            // macOS sleeps after 30 seconds whatever we do; answer before then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { allow() }
            onSleep { DispatchQueue.main.async { allow() } }
        default:
            break
        }
    }

    // MARK: - Hardware state

    /// `AppleClamshellState` on the power manager is true while the lid is shut.
    static var isLidClosed: Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? Bool) ?? false
    }

    static var hasExternalDisplay: Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) == 0
        }
    }
}

/// The hinge sensor, an Apple HID device (vendor 0x05AC, product 0x8104,
/// sensor usage page 0x20, orientation usage 0x8A). Feature report 1 holds the
/// angle in degrees as a little-endian 16-bit number after the report id.
final class LidAngleSensor {
    private let manager: IOHIDManager
    private let device: IOHIDDevice

    init?() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey: 0x05AC,
            kIOHIDProductIDKey: 0x8104,
            kIOHIDPrimaryUsagePageKey: 0x0020,
            kIOHIDPrimaryUsageKey: 0x008A,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
              let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let device = devices.first else { return nil }
        self.device = device
        guard angle() != nil else { return nil }
    }

    deinit { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

    /// Whether this Mac has the sensor, checked once.
    static let isPresent: Bool = LidAngleSensor() != nil

    func angle() -> Int? {
        var report = [UInt8](repeating: 0, count: 8)
        var length = report.count
        let result = report.withUnsafeMutableBufferPointer {
            IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 1, $0.baseAddress!, &length)
        }
        guard result == kIOReturnSuccess, length >= 3 else { return nil }
        let angle = Int(report[1]) | Int(report[2]) << 8
        return (0...360).contains(angle) ? angle : nil
    }
}
