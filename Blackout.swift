import AppKit
import IOKit.pwr_mgt

/// "Screens off" without the Mac locking: turns the external screens off (no signal, so each monitor goes to its
/// own standby) and keeps one screen on, black and dimmed to zero, to hold the windows and the Dock: the built-in,
/// else the main one. A screen macOS won't turn off is covered the same way. Virtual displays stay on, so apps
/// using them keep working. Keeps the displays awake. Calls `onUserReturn` on the first mouse move or key press.
/// The screens fade to black first, the kept one's backlight with them, and only then turn off.
@MainActor
final class Blackout {
    private static let turnedOffKey = "turnedOffDisplays"
    private static let turnedOffScreensKey = "turnedOffScreens"
    private static let fadeDuration: TimeInterval = 1.0
    private static let retryInterval: TimeInterval = 2.0
    private static var retry: Timer?
    private let onUserReturn: () -> Void
    private var windows: [(display: CGDirectDisplayID, window: NSWindow)] = []
    private var savedBrightness: [CGDirectDisplayID: Float] = [:]
    private var modes: [CGDirectDisplayID: CGDisplayMode] = [:]
    private var displayBlock: IOPMAssertionID = 0
    private var inputWatch: Timer?
    private var fade: Timer?
    private var screenChanges: NSObjectProtocol?
    private var shownAt = Date()

    init(onUserReturn: @escaping () -> Void) {
        self.onUserReturn = onUserReturn
    }

    func show() {
        // Screens still off from an earlier time stay noted, and `hide` turns them on with this time's.
        Self.retry?.invalidate()
        Self.retry = nil
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Let Claude Work: screens dark but awake, so the Mac doesn't lock" as CFString,
            &displayBlock)
        let physical = Displays.physical()
        let kept = physical.first { CGDisplayIsBuiltin($0) != 0 } ?? physical.first { $0 == CGMainDisplayID() }
        // The main screen goes off last: while it stays, the others keep their place and their black windows
        // still cover them. Gone first, the remaining screens move, and macOS may switch them to another resolution.
        let others = physical.filter { $0 != kept && $0 != CGMainDisplayID() }
            + physical.filter { $0 != kept && $0 == CGMainDisplayID() }
        windows = physical.map { ($0, blackWindow(on: $0)) }
        modes = Dictionary(uniqueKeysWithValues: physical.compactMap { display in
            CGDisplayCopyDisplayMode(display).map { (display, $0) }
        })
        if let kept, let brightness = Brightness.get(kept) {
            savedBrightness[kept] = brightness
        }
        NSCursor.setHiddenUntilMouseMoves(true)
        // The press itself (the menu click, the shortcut's key-up) isn't the user coming back; a move after
        // this second is, and stops the fade too.
        shownAt = Date().addingTimeInterval(1)
        let fadeStart = Date()
        fade = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepFade(since: fadeStart, thenTurnOff: others)
            }
        }
        screenChanges = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitWindows() }
        }
        inputWatch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.fitWindows()
                self?.checkForUserInput()
            }
        }
    }

    func hide() {
        fade?.invalidate()
        fade = nil
        if let screenChanges {
            NotificationCenter.default.removeObserver(screenChanges)
        }
        screenChanges = nil
        inputWatch?.invalidate()
        inputWatch = nil
        windows.forEach { $0.window.orderOut(nil) }
        windows = []
        restoreBrightness()
        Self.turnBackOn(keeping: modes)
        modes = [:]
        if displayBlock != 0 {
            IOPMAssertionRelease(displayBlock)
            displayBlock = 0
        }
    }

    /// Turns on the screens this app turned off: from `hide`, and at launch if a previous run ended without it
    /// (a crash or a forced quit). A screen that reconnected while off is back under a new ID, so the screens
    /// are found by what they are as well as by the IDs they had.
    ///
    /// A screen stays noted until it is on, and is tried again every few seconds: macOS may not turn one on
    /// (the lid closing, the Mac going to sleep), and a screen that isn't there at that moment comes back off.
    static func turnBackOn(keeping modes: [CGDirectDisplayID: CGDisplayMode] = [:]) {
        let defaults = UserDefaults.standard
        let savedIDs = defaults.array(forKey: turnedOffKey) as? [UInt32] ?? []
        let screens = notedScreens()
        let renumbered = Displays.turnedOff(screens).filter { !savedIDs.contains($0) }
        // In the reverse order they went off: the main screen first, so the others come back around it.
        Displays.setEnabled((savedIDs + renumbered).reversed(), true, keeping: modes)
        let stillOff = Displays.stillOff(screens)
        defaults.removeObject(forKey: turnedOffKey)
        if stillOff.isEmpty {
            defaults.removeObject(forKey: turnedOffScreensKey)
        } else {
            defaults.set(stillOff.map(\.saved), forKey: turnedOffScreensKey)
        }
        retry?.invalidate()
        retry = stillOff.isEmpty ? nil : Timer.scheduledTimer(withTimeInterval: retryInterval, repeats: false) { _ in
            MainActor.assumeIsolated { turnBackOn() }
        }
    }

    private static func notedScreens() -> [Screen] {
        (UserDefaults.standard.array(forKey: turnedOffScreensKey) as? [[String: UInt32]] ?? [])
            .compactMap(Screen.init(saved:))
    }

    /// Notes the screens before turning them off, so the next launch can turn them on if this one dies.
    private func turnOff(_ displays: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        Self.note(displays)
        let off = Displays.setEnabled(displays, false, keeping: modes)
        Self.note(off)
        return off
    }

    /// The screens noted before stay noted: one still off from an earlier time isn't among these displays.
    private static func note(_ displays: [CGDirectDisplayID]) {
        let screens = displays.compactMap(Screen.init)
        let earlier = notedScreens().filter { !screens.contains($0) }
        UserDefaults.standard.set(displays, forKey: turnedOffKey)
        UserDefaults.standard.set((earlier + screens).map(\.saved), forKey: turnedOffScreensKey)
    }

    /// One frame of the fade. The black comes on along a perceptual curve, so the screens darken evenly
    /// instead of holding bright and dropping at the end. At the end the other screens turn off.
    private func stepFade(since start: Date, thenTurnOff others: [CGDirectDisplayID]) {
        let progress = min(1, Date().timeIntervalSince(start) / Self.fadeDuration)
        let eased = progress * progress * (3 - 2 * progress)
        windows.forEach { $0.window.alphaValue = 1 - pow(1 - eased, 2.2) }
        for (display, brightness) in savedBrightness {
            Brightness.set(display, brightness * Float(1 - eased))
        }
        guard progress >= 1 else { return }
        fade?.invalidate()
        fade = nil
        let off = turnOff(others)
        windows.filter { off.contains($0.display) }.forEach { $0.window.orderOut(nil) }
        windows.removeAll { off.contains($0.display) }
        dim(others.filter { !off.contains($0) })  // a screen macOS won't turn off stays on, black and dimmed
        fitWindows()
    }

    /// Asks how long since the last input, so no Accessibility permission is needed. Only hardware input
    /// counts: events other apps post, and the ones macOS posts when screens turn off, don't.
    private func checkForUserInput() {
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
        if idle < Date().timeIntervalSince(shownAt) {
            onUserReturn()
        }
    }

    private func blackWindow(on display: CGDirectDisplayID) -> NSWindow {
        let frame = Displays.frame(of: display)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.backgroundColor = .black
        window.alphaValue = 0  // the fade brings it in
        window.level = NSWindow.Level(Int(CGShieldingWindowLevel()))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        return window
    }

    /// The screens move as the others turn off, so each black window follows its screen.
    private func fitWindows() {
        for (display, window) in windows where window.frame != Displays.frame(of: display) {
            window.setFrame(Displays.frame(of: display), display: true)
        }
    }

    private func dim(_ displays: [CGDirectDisplayID]) {
        for display in displays {
            guard let brightness = Brightness.get(display) else { continue }
            savedBrightness[display] = brightness
            Brightness.set(display, 0)
        }
    }

    private func restoreBrightness() {
        for (display, brightness) in savedBrightness {
            Brightness.set(display, brightness)
        }
        savedBrightness = [:]
    }
}

/// Screen brightness through Apple's private DisplayServices framework (what the brightness keys use).
/// Works for built-in and Apple-compatible displays; others return nil and are skipped.
private enum Brightness {
    private typealias GetFunction = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFunction = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFunction = load("DisplayServicesGetBrightness", as: GetFunction.self)
    private static let setFunction = load("DisplayServicesSetBrightness", as: SetFunction.self)

    private static func load<T>(_ name: String, as type: T.Type) -> T? {
        guard let symbol = dlsym(framework, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    static func get(_ display: CGDirectDisplayID) -> Float? {
        var brightness: Float = 0
        guard getFunction?(display, &brightness) == 0 else { return nil }
        return brightness
    }

    static func set(_ display: CGDirectDisplayID, _ brightness: Float) {
        _ = setFunction?(display, brightness)
    }
}
