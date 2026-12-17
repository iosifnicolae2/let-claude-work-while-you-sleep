import AppKit
import IOKit

/// Which displays are real screens, and turning a real screen off and on the way macOS does when one is
/// unplugged: no signal, so the monitor goes to its own standby (its buttons keep working).
/// Virtual displays (screen sharing, BetterDisplay, test displays) have no hardware behind them.
enum Displays {
    static func active() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        return Array(displays.prefix(Int(count)))
    }

    /// Every display macOS knows, the turned-off ones included (the CoreGraphics lists leave those out).
    static func all() -> [CGDirectDisplayID] {
        guard let displayList else { return active() }
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard displayList(UInt32(displays.count), &displays, &count) == .success else { return active() }
        return Array(displays.prefix(Int(count)))
    }

    /// The displays that show these screens and are turned off now, under whatever ID macOS gives them today.
    static func turnedOff(_ screens: [Screen]) -> [CGDirectDisplayID] {
        all().filter { display in
            CGDisplayIsOnline(display) == 0 && Screen(display).map(screens.contains) == true
        }
    }

    /// The screens among these that aren't back on: a display that shows one is turned off, or none is there
    /// (the Mac asleep, a dock or cable out), and a screen that comes back then comes back off.
    static func stillOff(_ screens: [Screen]) -> [Screen] {
        let on = online().compactMap(Screen.init)
        let off = turnedOff(screens).compactMap(Screen.init)
        return screens.filter { !on.contains($0) || off.contains($0) }
    }

    static func physical() -> [CGDirectDisplayID] {
        let screens = hardwareScreens()
        return active().filter { display in
            CGDisplayIsBuiltin(display) != 0 || screens.contains { screen in
                screen.vendor == CGDisplayVendorNumber(display)
                    && (screen.serial == nil || screen.serial == CGDisplaySerialNumber(display))
            }
        }
    }

    /// Turns each display off or on, one at a time and in the order given (macOS may refuse one); returns
    /// those it changed. Each step leaves a new set of screens, which macOS lays out the way it saved for that
    /// set, so the order matters. One change for them all doesn't help: macOS still takes them one by one, in
    /// an order of its own. macOS keeps a display off even after this app quits, so every way out must turn it
    /// back on.
    ///
    /// Each step also asks for `modes` on the screens on after it: the set in between may be saved with another
    /// resolution or refresh rate, and a screen switched to it goes dark and comes back (and again at the next
    /// step). A step macOS refuses that way is done again without them.
    @discardableResult
    static func setEnabled(_ displays: [CGDirectDisplayID], _ enabled: Bool,
                           keeping modes: [CGDirectDisplayID: CGDisplayMode] = [:]) -> [CGDirectDisplayID] {
        let onAtStart = Set(online())
        var changed: [CGDirectDisplayID] = []
        for display in displays {
            let stepped = Set(changed + [display])
            let onAfter = enabled ? onAtStart.union(stepped) : onAtStart.subtracting(stepped)
            let kept = modes.filter { onAfter.contains($0.key) }
            if configure(display, enabled, kept) || (!kept.isEmpty && configure(display, enabled, [:])) {
                changed.append(display)
            }
        }
        return changed
    }

    private static func configure(_ display: CGDirectDisplayID, _ enabled: Bool,
                                  _ modes: [CGDirectDisplayID: CGDisplayMode]) -> Bool {
        guard let configureEnabled else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard configureEnabled(config, display, enabled) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        for (screen, mode) in modes {
            _ = CGConfigureDisplayWithDisplayMode(config, screen, mode, nil)
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private static func online() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &displays, &count)
        return Array(displays.prefix(Int(count)))
    }

    /// A display's frame in AppKit's coordinates, current even while the layout is changing.
    static func frame(of display: CGDirectDisplayID) -> NSRect {
        let bounds = CGDisplayBounds(display)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: bounds.minX, y: mainHeight - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    // SkyLight's private call behind "disconnect display" in BetterDisplay.
    private typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private static let configureEnabled = dlsym(
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY), "SLSConfigureDisplayEnabled"
    ).map { unsafeBitCast($0, to: ConfigureEnabled.self) }

    private typealias DisplayList = @convention(c) (
        UInt32, UnsafeMutablePointer<CGDirectDisplayID>, UnsafeMutablePointer<UInt32>) -> CGError
    private static let displayList = dlsym(
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY), "SLSGetDisplayList"
    ).map { unsafeBitCast($0, to: DisplayList.self) }

    /// Vendor and serial of every real screen, as the graphics hardware (IOKit) sees them.
    private static func hardwareScreens() -> [(vendor: UInt32, serial: UInt32?)] {
        var screens: [(vendor: UInt32, serial: UInt32?)] = []
        each("IOMobileFramebuffer") { service in  // Apple silicon
            guard let attributes = property(service, "DisplayAttributes") as? [String: Any],
                  let product = attributes["ProductAttributes"] as? [String: Any],
                  let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value else { return }
            screens.append((vendor, (product["SerialNumber"] as? NSNumber)?.uint32Value))
        }
        each("IODisplayConnect") { service in  // Intel
            guard let vendor = (property(service, "DisplayVendorID") as? NSNumber)?.uint32Value else { return }
            screens.append((vendor, (property(service, "DisplaySerialNumber") as? NSNumber)?.uint32Value))
        }
        return screens
    }

    private static func each(_ serviceClass: String, _ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass), &iterator) == KERN_SUCCESS
        else { return }
        while case let service = IOIteratorNext(iterator), service != 0 {
            body(service)
            IOObjectRelease(service)
        }
        IOObjectRelease(iterator)
    }

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

/// A screen as its EDID names it. Its display ID doesn't last: a screen that reconnects while it is off
/// (the Mac sleeps, a dock or cable drops) comes back under a new ID, still off.
struct Screen: Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32

    init?(_ display: CGDirectDisplayID) {
        self.init(vendor: CGDisplayVendorNumber(display), model: CGDisplayModelNumber(display),
                  serial: CGDisplaySerialNumber(display))
    }

    init?(saved: [String: UInt32]) {
        guard let vendor = saved["vendor"], let model = saved["model"], let serial = saved["serial"] else { return nil }
        self.init(vendor: vendor, model: model, serial: serial)
    }

    private init?(vendor: UInt32, model: UInt32, serial: UInt32) {
        guard vendor != 0 else { return nil }  // an ID macOS no longer knows reads as all zeros
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }

    var saved: [String: UInt32] { ["vendor": vendor, "model": model, "serial": serial] }
}
