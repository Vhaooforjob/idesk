import AppKit
import ApplicationServices

/// AX registrations belong to individual applications and windows. Unsupported
/// notifications are harmless: the rule service retains a polling fallback.
///
/// Registering waits for each app to answer, so it happens on a background
/// queue; an app that is frozen must not freeze iDesk.
@MainActor
final class WindowEventObserver {
    /// One app's observer and the windows it already watches. Only touched on
    /// the registration queue, apart from adding and removing its source.
    private final class Registration: @unchecked Sendable {
        let observer: AXObserver
        var windows: [AXUIElement] = []
        init(observer: AXObserver) { self.observer = observer }
    }

    private var registrations: [pid_t: Registration] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    private var coalescing: Task<Void, Never>?
    private var coalescingUntil: ContinuousClock.Instant?
    var onChange: (() async -> Void)?
    private var active = false
    private var registering = false
    private var needsAnotherPass = false
    private let queue = DispatchQueue(label: "dev.idesk.window-events", qos: .utility)

    /// A new window should move to its desktop right away. Titles change all
    /// the time (a page, a terminal, a timer), so they can wait and add up.
    private static let newWindowDelay = Duration.milliseconds(350)
    private static let otherChangeDelay = Duration.seconds(2)
    nonisolated private static let timeout: Float = 0.2

    deinit {
        coalescing?.cancel()
        for registration in registrations.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        }
        for token in workspaceTokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    }

    func start() {
        guard !active else { return }
        active = true
        refresh()
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh(); self?.changed() }
            })
        }
    }

    func stop() {
        active = false
        coalescing?.cancel()
        coalescing = nil
        for pid in Array(registrations.keys) { forget(pid) }
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens = []
    }

    private func forget(_ pid: pid_t) {
        guard let registration = registrations.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
    }

    /// Watches apps and windows that are not watched yet.
    func refresh() {
        guard active, AXIsProcessTrusted() else { return }
        guard !registering else { needsAnotherPass = true; return }
        let own = ProcessInfo.processInfo.processIdentifier
        let pids = Set(NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }.map(\.processIdentifier))
        for pid in Array(registrations.keys) where !pids.contains(pid) { forget(pid) }
        for pid in pids where registrations[pid] == nil {
            guard let registration = makeRegistration(for: pid) else { continue }
            registrations[pid] = registration
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        }
        let current = registrations
        // Only a value handed back to AX; the callback runs on the main run
        // loop, and the sources are removed before this object goes away.
        let context = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        registering = true
        queue.async { [weak self] in
            for (pid, registration) in current { Self.watch(pid, with: registration, context: context) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.registering = false
                    guard self.needsAnotherPass else { return }
                    self.needsAnotherPass = false
                    self.refresh()
                }
            }
        }
    }

    private func makeRegistration(for pid: pid_t) -> Registration? {
        var observer: AXObserver?
        let result = AXObserverCreate(pid, { _, _, notification, context in
            guard let context else { return }
            let isNew = notification as String == kAXWindowCreatedNotification
            MainActor.assumeIsolated {
                Unmanaged<WindowEventObserver>.fromOpaque(context).takeUnretainedValue().changed(isNewWindow: isNew)
            }
        }, &observer)
        guard result == .success, let observer else { return nil }
        return Registration(observer: observer)
    }

    nonisolated private static func watch(_ pid: pid_t, with registration: Registration, context: UInt) {
        let context = UnsafeMutableRawPointer(bitPattern: context)
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, timeout)
        var windows: CFTypeRef?
        // Asked first: an app that does not answer is tried again next time.
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement] else { return }
        // Adding it again only reports that it is already there.
        _ = AXObserverAddNotification(registration.observer, application, kAXWindowCreatedNotification as CFString, context)
        registration.windows.removeAll { !list.contains($0) }
        for window in list where !registration.windows.contains(window) {
            AXUIElementSetMessagingTimeout(window, timeout)
            for name in [kAXTitleChangedNotification, kAXUIElementDestroyedNotification,
                         kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification] {
                if AXObserverAddNotification(registration.observer, window, name as CFString, context) == .cannotComplete { return }
            }
            registration.windows.append(window)
        }
    }

    func changed(isNewWindow: Bool = true) {
        guard active else { return }
        let deadline = ContinuousClock.now + (isNewWindow ? Self.newWindowDelay : Self.otherChangeDelay)
        // Keep an earlier appointment: a title that never stops changing
        // must neither postpone the scan nor trigger one each time.
        if coalescing != nil, let coalescingUntil, coalescingUntil <= deadline { return }
        coalescing?.cancel()
        coalescingUntil = deadline
        coalescing = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.active else { return }
            // Only debounce work that has not started. A new notification must
            // not cancel verification of a window move already sent to macOS.
            self.coalescing = nil
            self.refresh()
            await self.onChange?()
        }
    }
}
