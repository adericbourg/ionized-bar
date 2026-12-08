import AppKit
@preconcurrency import ApplicationServices
import IonizedBarCore

struct TrackedWindow: Sendable {
    let element: AXUIElement
    /// Assigned at first read and kept: AX lists windows front to back, which changes with focus.
    let order: Int
    let pid: pid_t
    let appName: String
    let title: String
    /// AX coordinates: origin at the primary display's top-left.
    let frame: CGRect
    let isMinimized: Bool
    let isFullScreen: Bool
    var isFocused: Bool
    /// Shown in the taskbar. The other windows are only pushed off the bar.
    var isEntry = true
}

/// Confined to its own thread: every entry point hops there, and the observer callbacks run there.
final class WindowTracker: @unchecked Sendable {
    private struct App {
        let name: String
        let element: AXUIElement
        let observer: AXObserver
        var retry: Timer?
        /// `isFocused` here only means focused within the app; `publish()` applies the frontmost pid.
        var windows: [CachedWindow] = []
        /// Outlives the cache: a read can miss a window that is still there, or AX can omit it on another Space.
        var orders: [AXUIElement: Int] = [:]
    }

    private struct CachedWindow {
        let window: TrackedWindow
        /// Tested at publish, not at read: it depends on the hidden state, and hiding fires no read.
        let subrole: String?
    }

    private static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXWindowMovedNotification,
        kAXWindowResizedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification, kAXUIElementDestroyedNotification, kAXApplicationShownNotification
    ]
    private static let fullScreenAttribute = "AXFullScreen"
    private static let windowAttributes = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute, kAXSubroleAttribute, fullScreenAttribute]
    private static let fastAttachRetries = 10

    /// The windows to show, then every window not known to be destroyed, including those filtered out of the first.
    private let onChange: @Sendable ([TrackedWindow], sending Set<AXUIElement>) -> Void
    private var runLoop: CFRunLoop!
    private var apps: [pid_t: App] = [:]
    private var nextOrder = 0
    private var dirty: Set<pid_t> = []
    /// Moved or resized since the last refresh: the AX frame and the CG bounds may disagree for now.
    private var moving: Set<AXUIElement> = []
    /// Passed the last Space check. A window starts leaving the CG list before its app posts anything (measured on a
    /// minimize), so only a fresh read of its app can drop it: another app's refresh would judge it on a stale state.
    // shortcut: a window moved to another Space with no AX notification keeps its entry until its app is read again; re-check every window on a timer if that shows up.
    private var onSpace: Set<AXUIElement> = []
    private var trailingPids: Set<pid_t> = []
    private var frontmost: pid_t?
    private var debounce: Timer?
    private var refreshDeadline: Date?
    private var retrying: Set<pid_t> = []
    private var retryTimer: Timer?
    private var trailingPublish: Timer?
    private var hasLoggedApiDisabled = false
    /// Waiting for their deminiaturized notification, to be raised.
    // ponytail: an app that never posts it leaves an entry, and its next deminiaturize raises the window; expire entries if that shows up.
    private var restoring: [AXUIElement: TrackedWindow] = [:]
    /// In AX coordinates, one per display. Empty when the setting is off.
    private var jointAreas: [CGRect] = []
    /// The current drag, for as long as the button is held, even with nothing to follow: a window that lines up
    /// with another one halfway through a drag was not joint with it when the drag started.
    private var jointDrag: JointResize<TrackedWindow>?
    private var jointDragTick: Timer?

    init(onChange: @escaping @Sendable ([TrackedWindow], sending Set<AXUIElement>) -> Void) {
        self.onChange = onChange
        let ready = DispatchSemaphore(value: 0)
        Thread { [self] in
            // Applies to every AX element of the process, and bounds how long one app can stall the others.
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
            runLoop = CFRunLoopGetCurrent()
            // A run loop without sources exits immediately.
            RunLoop.current.add(Port(), forMode: .default)
            ready.signal()
            CFRunLoopRun()
        }.start()
        ready.wait()
    }

    func addApp(pid: pid_t) {
        onThread { [self] in
            var maybeObserver: AXObserver?
            let error = AXObserverCreate(pid, { _, element, notification, refcon in
                Unmanaged<WindowTracker>.fromOpaque(refcon!).takeUnretainedValue().handle(notification, on: element)
            }, &maybeObserver)
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
            guard let observer = maybeObserver else {
                log("no AX observer for \(name) pid=\(pid): \(error.rawValue)")
                return
            }
            CFRunLoopAddSource(runLoop, AXObserverGetRunLoopSource(observer), .defaultMode)
            apps[pid] = App(name: name, element: AXUIElementCreateApplication(pid), observer: observer)
            attach(pid, fastRetriesLeft: Self.fastAttachRetries)
        }
    }

    func removeApp(pid: pid_t) {
        onThread { [self] in
            guard apps[pid] != nil else { return }
            drop(pid)
            publish(rechecking: [])
        }
    }

    func markAllDirty() {
        onThread { [self] in
            // An app still attaching may never answer, and gets read once its attach succeeds.
            dirty.formUnion(Set(apps.filter { $0.value.retry == nil }.keys).subtracting(retrying))
            scheduleRefresh()
        }
    }

    func setFrontmost(pid: pid_t) {
        onThread { [self] in
            frontmost = pid
            scheduleRefresh()
        }
    }

    func raise(_ window: TrackedWindow) {
        // The bar's panel never activates the bar, which has to be active to yield activation to the window's app.
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            MainActor.assumeIsolated {
                NSApp.activate()
                NSApp.yieldActivation(to: app)
            }
        }
        onThread { [self] in performRaise(window, isYielding: true) }
    }

    func minimize(_ window: TrackedWindow) {
        onThread { [self] in
            set(kAXMinimizedAttribute, to: true, on: window.element, of: window)
        }
    }

    func restore(_ window: TrackedWindow) {
        onThread { [self] in
            // Deminiaturizing blocks the app past the messaging timeout, whichever call starts it: a raise times out,
            // and an activation is accepted then lost (measured on Firefox). So the raise waits for the notification.
            restoring[window.element] = window
            set(kAXMinimizedAttribute, to: false, on: window.element, of: window)
        }
    }

    func close(_ window: TrackedWindow) {
        onThread { [self] in
            var button: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(window.element, kAXCloseButtonAttribute as CFString, &button)
            // The app supplies the value, and a cast to a CF type never fails.
            guard error == .success, let button, CFGetTypeID(button) == AXUIElementGetTypeID() else {
                log("no close button on \(window.appName) pid=\(window.pid): AX error \(error.rawValue)")
                return
            }
            perform(kAXPressAction, on: button as! AXUIElement, of: window)
        }
    }

    /// `origin` is in AX coordinates. The size stays: for parking a window on another desktop and bringing it back.
    func move(_ window: TrackedWindow, to origin: CGPoint) {
        onThread { [self] in setOrigin(window, origin) }
    }

    /// Waits for the writes, for quitting: the process exits right after. The messaging timeout bounds each write.
    func moveNow(_ moves: [(window: TrackedWindow, origin: CGPoint)]) {
        guard !moves.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        onThread { [self] in
            for (window, origin) in moves { setOrigin(window, origin) }
            done.signal()
        }
        done.wait()
    }

    private func setOrigin(_ window: TrackedWindow, _ origin: CGPoint) {
        var value = origin
        set(kAXPositionAttribute, to: AXValueCreate(.cgPoint, &value)!, on: window.element, of: window)
        // Not every app posts moved for an AX write.
        moving.insert(window.element)
        markDirty(window.pid)
    }

    /// `target` is in AX coordinates. `onStale` runs when the frame has moved on from `window.frame`, so nothing was written.
    func push(_ window: TrackedWindow, to target: CGRect, onStale: @escaping @Sendable () -> Void) {
        onThread { [self] in
            var values: CFArray?
            let attributes = [kAXPositionAttribute, kAXSizeAttribute, Self.fullScreenAttribute] as CFArray
            let error = AXUIElementCopyMultipleAttributeValues(window.element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
            guard error == .success, let current = values as? [Any], current.count == 3,
                  let position = axValue(current[0], .cgPoint, CGPoint.zero),
                  let size = axValue(current[1], .cgSize, CGSize.zero) else {
                log("reading the frame to push failed for \(window.appName) pid=\(window.pid): AX error \(error.rawValue)")
                return
            }
            guard current[2] as? Bool != true else { return }
            guard CGRect(origin: position, size: size) == window.frame else {
                // Its move may have posted nothing, and the cached frame would stay stale.
                moving.insert(window.element)
                markDirty(window.pid)
                onStale()
                return
            }
            // Size first: the window then fits on screen when it moves, so nothing clamps the move.
            if target.size != size {
                var value = target.size
                set(kAXSizeAttribute, to: AXValueCreate(.cgSize, &value)!, on: window.element, of: window)
            }
            if target.origin != position {
                var value = target.origin
                set(kAXPositionAttribute, to: AXValueCreate(.cgPoint, &value)!, on: window.element, of: window)
            }
            // Not every app posts moved and resized for an AX write, and the push's result comes from the next read.
            moving.insert(window.element)
            markDirty(window.pid)
        }
    }

    func setJointAreas(_ areas: [CGRect]) {
        onThread { [self] in jointAreas = areas }
    }

    private var isLeftButtonDown: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }

    private func followResize(of element: AXUIElement) {
        guard !jointAreas.isEmpty, isLeftButtonDown else { return }
        if jointDrag == nil { startJointDrag(of: element) }
        // The other windows' notifications are the echo of our own writes.
        guard let driver = jointDrag?.driver.element, CFEqual(driver, element) else { return }
        followDriver()
    }

    /// From the cache, which still holds the frames from before the drag.
    private func startJointDrag(of element: AXUIElement) {
        let windows = apps.values.flatMap(\.windows).map(\.window).filter { onSpace.contains($0.element) && !$0.isMinimized && !$0.isFullScreen }
        guard let driver = windows.first(where: { CFEqual($0.element, element) }) else { return }
        let others = windows.filter { !CFEqual($0.element, element) }.map { (window: $0, frame: $0.frame) }
        jointDrag = JointResize(driver: driver, frame: driver.frame, others: others, areas: jointAreas)
        // A mouse release posts nothing.
        jointDragTick = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [self] _ in
            if !isLeftButtonDown { endJointDrag() }
        }
    }

    /// A write can take 240 ms (measured on Zentty) and notifications pile up behind it. They read the latest frame, so all but the first write nothing.
    private func followDriver() {
        guard var drag = jointDrag, drag.isFollowing, let frame = readFrame(drag.driver.element) else { return }
        let writes = drag.follow(driverFrame: frame)
        jointDrag = drag
        for (window, target) in writes { place(window, at: target) }
    }

    private func endJointDrag() {
        jointDragTick?.invalidate()
        jointDragTick = nil
        followDriver()
        defer { jointDrag = nil }
        guard var drag = jointDrag, drag.isFollowing, let frame = readFrame(drag.driver.element) else { return }
        let followerFrames = drag.followers.compactMap { readFrame($0.element) }
        guard followerFrames.count == drag.followers.count, let snapped = drag.snapBack(driverFrame: frame, followerFrames: followerFrames) else { return }
        place(drag.driver, at: snapped)
        // The other followers went as far as the driver did.
        for (window, target) in drag.follow(driverFrame: snapped) { place(window, at: target) }
    }

    private func readFrame(_ element: AXUIElement) -> CGRect? {
        var values: CFArray?
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let current = values as? [Any], current.count == 2,
              let position = axValue(current[0], .cgPoint, CGPoint.zero),
              let size = axValue(current[1], .cgSize, CGSize.zero) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// Size first, then the origin from the size the window accepted.
    private func place(_ window: TrackedWindow, at target: CGRect) {
        guard let current = readFrame(window.element) else { return }
        var size = target.size
        set(kAXSizeAttribute, to: AXValueCreate(.cgSize, &size)!, on: window.element, of: window)
        guard let resized = readFrame(window.element) else { return }
        var origin = anchoredOrigin(target: target, current: current, actualSize: resized.size)
        set(kAXPositionAttribute, to: AXValueCreate(.cgPoint, &origin)!, on: window.element, of: window)
        // Not every app posts moved and resized for an AX write.
        moving.insert(window.element)
        markDirty(window.pid)
    }

    /// Without a yield, AX frontmost: NSRunningApplication.activate is unreliable from a background app since macOS 14's
    /// cooperative activation. AX frontmost brings all the app's windows forward, as Cmd-Tab does.
    private func performRaise(_ window: TrackedWindow, isYielding: Bool = false) {
        if let app = NSRunningApplication(processIdentifier: window.pid), app.isHidden, !app.unhide() {
            log("unhide failed for \(window.appName) pid=\(window.pid)")
        }
        if !isYielding { makeFrontmost(window) }
        set(kAXMainAttribute, to: true, on: window.element, of: window)
        perform(kAXRaiseAction, on: window.element, of: window)
        guard isYielding else { return }
        // Without .activateAllWindows only the main window, the one just raised, comes forward: the app's windows on other displays stay behind.
        DispatchQueue.main.async { [self] in
            guard let app = NSRunningApplication(processIdentifier: window.pid) else { return }
            app.activate(from: .current, options: [])
            // An accepted request can still not activate the app, and activation lands a moment later.
            // A declined one leaves the bar active; any other active app means the user has moved on.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
                guard NSApp.isActive, !app.isActive, !app.isTerminated else { return }
                log("activation declined for \(window.appName) pid=\(window.pid)")
                onThread { [self] in makeFrontmost(window) }
            }
        }
    }

    private func makeFrontmost(_ window: TrackedWindow) {
        set(kAXFrontmostAttribute, to: true, on: AXUIElementCreateApplication(window.pid), of: window)
    }

    private func set(_ attribute: String, to value: Bool, on element: AXUIElement, of window: TrackedWindow) {
        set(attribute, to: value as CFBoolean, on: element, of: window)
    }

    private func set(_ attribute: String, to value: CFTypeRef, on element: AXUIElement, of window: TrackedWindow) {
        let error = AXUIElementSetAttributeValue(element, attribute as CFString, value)
        if error != .success {
            log("setting \(attribute) failed for \(window.appName) pid=\(window.pid): AX error \(error.rawValue)")
        }
    }

    private func perform(_ action: String, on element: AXUIElement, of window: TrackedWindow) {
        let error = AXUIElementPerformAction(element, action as CFString)
        if error != .success {
            log("\(action) failed for \(window.appName) pid=\(window.pid): AX error \(error.rawValue)")
        }
    }

    private func onThread(_ block: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    private func handle(_ notification: CFString, on element: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return }
        // On a window element this notification never fires (macOS 27.2). On the app element it
        // fires for every destroyed descendant, so keep only the windows.
        if notification as String == kAXUIElementDestroyedNotification {
            // ponytail: a window whose notification never comes keeps its entry until the app quits, one Int each; sweep with a full window list if that ever adds up.
            apps[pid]?.orders[element] = nil
            guard apps[pid]?.windows.contains(where: { CFEqual($0.window.element, element) }) == true else { return }
        }
        // Deminiaturize: the CG list lags, so the first publish could filter the restored window.
        if [kAXWindowMovedNotification, kAXWindowResizedNotification, kAXWindowDeminiaturizedNotification].contains(notification as String) {
            moving.insert(element)
        }
        if notification as String == kAXWindowResizedNotification {
            followResize(of: element)
        }
        if notification as String == kAXWindowDeminiaturizedNotification, let window = restoring.removeValue(forKey: element) {
            performRaise(window)
        }
        markDirty(pid)
    }

    private func attach(_ pid: pid_t, fastRetriesLeft: Int) {
        guard let app = apps[pid] else { return }
        // Unretained: the tracker lives as long as the process.
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.appNotifications {
            switch AXObserverAddNotification(app.observer, app.element, name as CFString, refcon) {
            case .success, .notificationAlreadyRegistered, .notificationUnsupported:
                continue
            case .cannotComplete:
                // Keeps going until removeApp: knownPids still holds the pid, so it would never come back.
                if fastRetriesLeft == 0 { log("\(app.name) pid=\(pid) not answering; retrying attach every 5s") }
                apps[pid]?.retry = Timer.scheduledTimer(withTimeInterval: fastRetriesLeft > 0 ? 0.5 : 5, repeats: false) { [self] _ in
                    attach(pid, fastRetriesLeft: fastRetriesLeft - 1)
                }
                return
            case let error:
                log("not tracking \(app.name) pid=\(pid): AX error \(error.rawValue)")
                drop(pid)
                return
            }
        }
        apps[pid]?.retry = nil
        markDirty(pid)
    }

    private func drop(_ pid: pid_t) {
        guard let app = apps.removeValue(forKey: pid) else { return }
        app.retry?.invalidate()
        CFRunLoopRemoveSource(runLoop, AXObserverGetRunLoopSource(app.observer), .defaultMode)
        dirty.remove(pid)
        retrying.remove(pid)
    }

    private func markDirty(_ pid: pid_t) {
        // The retry timer re-reads it within 1s: its notifications must not restart the debounce.
        guard !retrying.contains(pid) else { return }
        dirty.insert(pid)
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        // The deadline stops an app retitling faster than the debounce from starving every app.
        let deadline = refreshDeadline ?? Date(timeIntervalSinceNow: 0.5)
        refreshDeadline = deadline
        debounce?.invalidate()
        debounce = Timer.scheduledTimer(withTimeInterval: min(0.1, deadline.timeIntervalSinceNow), repeats: false) { [self] _ in refresh() }
    }

    private func refresh() {
        let pids = dirty
        dirty = []
        refreshDeadline = nil
        read(pids)
        publish(rechecking: pids)
        moving = []
        // Re-evaluates the Space check on what the first publish let through or filtered too early:
        // the CG list lags behind AX after a move, a Space switch or a deminiaturize.
        trailingPublish?.invalidate()
        trailingPids.formUnion(pids)
        trailingPublish = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [self] _ in
            publish(rechecking: trailingPids)
            trailingPids = []
        }
    }

    private func retryReads() {
        retryTimer = nil
        let pids = retrying
        read(pids)
        if retrying != pids { publish(rechecking: pids) }
    }

    /// A failed read keeps the cache and moves to the retry timer, so a hung app costs at most
    /// one messaging timeout per second, whatever the other apps are doing.
    private func read(_ pids: Set<pid_t>) {
        for pid in pids.sorted() {
            guard let app = apps[pid] else { continue }
            if let windows = readWindows(pid: pid, app: app) {
                apps[pid]?.windows = windows
                retrying.remove(pid)
            } else if retrying.insert(pid).inserted {
                log("read failed for \(app.name) pid=\(pid); retrying")
            }
        }
        if !retrying.isEmpty && retryTimer == nil {
            retryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [self] _ in retryReads() }
        }
    }

    /// `rechecking`: the apps just read, whose windows can fail the Space check; the others keep a pass they already have.
    private func publish(rechecking pids: Set<pid_t>) {
        let onScreen = onScreenWindows()
        var passed: Set<AXUIElement> = []
        let windows = apps.keys.flatMap { pid in
            let isAppHidden = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
            return apps[pid]!.windows.compactMap { cached -> TrackedWindow? in
                var window = cached.window
                window.isEntry = isRealWindow(subrole: cached.subrole, isMinimized: window.isMinimized, isAppHidden: isAppHidden)
                guard window.isEntry || isPushable(subrole: cached.subrole) else { return nil }
                // A failed read leaves a stale frame. Measured on TextEdit: the first read after a minimize fails.
                guard (!pids.contains(pid) && onSpace.contains(window.element)) || retrying.contains(pid) || moving.contains(window.element) || isOnCurrentSpace(pid: pid, frame: window.frame, isMinimized: window.isMinimized, isAppHidden: isAppHidden, onScreen: onScreen) else { return nil }
                passed.insert(window.element)
                window.isFocused = window.isFocused && pid == frontmost
                return window
            }
        }
        onSpace = passed
        onChange(windows.sorted { $0.order < $1.order }, Set(apps.values.flatMap(\.orders.keys)))
    }

    /// Reads only the owner and the bounds: nothing here needs Screen Recording.
    private func onScreenWindows() -> [OnScreenWindow] {
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return infos.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID] as? Int32,
                  let boundsValue = info[kCGWindowBounds],
                  let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary) else { return nil }
            return OnScreenWindow(pid: pid, bounds: bounds)
        }
    }

    /// Nil when the read failed, stopping at the first failure so a hung app stalls this thread once.
    private func readWindows(pid: pid_t, app: App) -> [CachedWindow]? {
        var windowsValue: CFTypeRef?
        let windowsError = AXUIElementCopyAttributeValue(app.element, kAXWindowsAttribute as CFString, &windowsValue)
        guard windowsError == .success else {
            if windowsError == .apiDisabled && !hasLoggedApiDisabled {
                hasLoggedApiDisabled = true
                log("Accessibility permission lost; window list frozen")
            }
            return isAbsent(windowsError) ? [] : nil
        }
        let elements = windowsValue as? [AXUIElement] ?? []
        guard !elements.isEmpty else { return [] }

        var focusedValue: CFTypeRef?
        let focusedError = AXUIElementCopyAttributeValue(app.element, kAXFocusedWindowAttribute as CFString, &focusedValue)
        guard focusedError == .success || isAbsent(focusedError) else { return nil }

        var windows: [CachedWindow] = []
        // Apps supply this list, and a window listed twice would be two entries with one identity.
        var listed: Set<AXUIElement> = []
        for element in elements where listed.insert(element).inserted {
            var values: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(element, Self.windowAttributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
            guard error == .success else {
                if isAbsent(error) { continue }
                return nil
            }
            guard let attributes = values as? [Any], attributes.count == 6 else { continue }
            // Each attribute's own error comes back as an AXValue in the array.
            // Not for AXFullScreen: an app failing on that alone must not freeze its windows in the bar.
            let hasFailedAttribute = attributes.prefix(5).contains { value in
                axValue(value, .axError, AXError.success).map { !isAbsent($0) } ?? false
            }
            guard !hasFailedAttribute else { return nil }
            guard let position = axValue(attributes[1], .cgPoint, CGPoint.zero),
                  let size = axValue(attributes[2], .cgSize, CGSize.zero) else { continue }
            let order: Int
            if let known = apps[pid]?.orders[element] {
                order = known
            } else {
                order = nextOrder
                nextOrder += 1
                apps[pid]?.orders[element] = order
            }
            windows.append(CachedWindow(window: TrackedWindow(
                element: element,
                order: order,
                pid: pid,
                appName: app.name,
                title: attributes[0] as? String ?? "",
                frame: CGRect(origin: position, size: size),
                isMinimized: attributes[3] as? Bool ?? false,
                isFullScreen: attributes[5] as? Bool ?? false,
                isFocused: focusedValue.map { CFEqual($0, element) } ?? false
            ), subrole: attributes[4] as? String))
        }
        return windows
    }

    /// The thing being read is not there, as opposed to the read having failed.
    private func isAbsent(_ error: AXError) -> Bool {
        [.noValue, .attributeUnsupported, .invalidUIElement].contains(error)
    }

    private func axValue<T: BitwiseCopyable>(_ value: Any, _ type: AXValueType, _ initial: T) -> T? {
        let object = value as CFTypeRef
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        var result = initial
        return AXValueGetValue(object as! AXValue, type, &result) ? result : nil
    }
}
