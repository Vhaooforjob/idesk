import AppKit
import ApplicationServices

/// Captured before a menu opens; never replaced with whichever window happens
/// to be focused after the user chooses a destination.
struct WindowSelection: Equatable {
    let id: CGWindowID
    let processID: pid_t
    let sourceSpaceID: Int
}

struct WindowListEntry {
    let id: CGWindowID
    let processID: pid_t
    let appName: String
    let title: String
    var icon: NSImage? = nil
    var bundleID: String? = nil
    var frame: CGRect? = nil
    var desktopName: String = ""
    var isMinimized = false
}

struct WindowCandidate: Identifiable {
    let selection: WindowSelection
    let appName: String
    let title: String
    var icon: NSImage? = nil
    var id: CGWindowID { selection.id }
    var bundleID: String? = nil
    var frame: CGRect? = nil
    var desktopName: String = ""
    var isMinimized = false
}

@MainActor
protocol WindowMoving: AnyObject {
    func availableWindows() async throws -> [WindowCandidate]
    func captureFocusedWindow() throws -> WindowSelection
    /// The same window, without making the main thread wait for its app.
    func captureFocusedWindowInBackground() async throws -> WindowSelection
    func move(_ window: WindowSelection, to destination: DesktopSpace) async throws
    func focus(_ window: WindowSelection) throws
    func setFrame(_ frame: CGRect, of window: WindowSelection) throws
}

enum WindowMoveError: LocalizedError, Equatable {
    case needsPermission, noWindow, unsupportedWindow, unavailable, staleWindow, invalidDestination, refused, followFailed

    var errorDescription: String? {
        switch self {
        case .needsPermission: String(localized: "Allow iDesk in System Settings → Privacy & Security → Accessibility to move windows.")
        case .noWindow: String(localized: "Select an application window first, then try again.")
        case .unsupportedWindow: String(localized: "Use a regular window on one desktop. Exit full screen or Split View, and unpin windows assigned to all desktops.")
        case .unavailable: String(localized: "Moving windows is not available on this version of macOS.")
        case .staleWindow: String(localized: "The selected window was closed or moved. Select it again and retry.")
        case .invalidDestination: String(localized: "Choose another desktop on the same display as the selected window.")
        case .refused: String(localized: "macOS did not move the window. You can move it manually in Mission Control.")
        case .followFailed: String(localized: "The window moved, but iDesk could not switch to its desktop. Open that desktop from Mission Control.")
        }
    }
}

/// Injectable boundary: tests never move real application windows.
@MainActor
protocol WindowMoveSystem: AnyObject {
    func windows() async throws -> [WindowListEntry]
    func focusedWindow() throws -> (id: CGWindowID, processID: pid_t)
    func focusedWindowInBackground() async throws -> (id: CGWindowID, processID: pid_t)
    func validate(_ window: WindowSelection) throws
    func spaces(for window: CGWindowID) throws -> [Int]
    func move(_ window: CGWindowID, to space: Int) throws
    func focus(_ window: WindowSelection) throws
    func setFrame(_ frame: CGRect, of window: WindowSelection) throws
}

@MainActor
final class WindowMoveService: WindowMoving {
    private let system: WindowMoveSystem
    private let readSpaces: () -> [DesktopSpace]

    convenience init() {
        self.init(system: SkyLightWindowSystem(), readSpaces: SpaceService.read)
    }

    init(system: WindowMoveSystem, readSpaces: @escaping () -> [DesktopSpace]) {
        self.system = system
        self.readSpaces = readSpaces
    }

    func captureFocusedWindow() throws -> WindowSelection {
        try selection(of: system.focusedWindow())
    }

    func captureFocusedWindowInBackground() async throws -> WindowSelection {
        try selection(of: await system.focusedWindowInBackground())
    }

    private func selection(of window: (id: CGWindowID, processID: pid_t)) throws -> WindowSelection {
        let memberships = try system.spaces(for: window.id)
        guard memberships.count == 1,
              let source = readSpaces().first(where: { $0.managedID == memberships[0] }),
              source.kind == .desktop, source.isCurrent else { throw WindowMoveError.unsupportedWindow }
        return WindowSelection(id: window.id, processID: window.processID, sourceSpaceID: source.managedID)
    }

    func availableWindows() async throws -> [WindowCandidate] {
        let windows = try await system.windows()
        let spaces = readSpaces()
        var seen = Set<CGWindowID>()
        return windows.compactMap { window in
            guard seen.insert(window.id).inserted,
                  let memberships = try? system.spaces(for: window.id), memberships.count == 1,
                  let source = spaces.first(where: { $0.managedID == memberships[0] }),
                  source.kind == .desktop else { return nil }
            return WindowCandidate(
                selection: WindowSelection(id: window.id, processID: window.processID, sourceSpaceID: source.managedID),
                appName: window.appName, title: window.title, icon: window.icon, bundleID: window.bundleID, frame: window.frame, isMinimized: window.isMinimized)
        }
    }

    func move(_ window: WindowSelection, to destination: DesktopSpace) async throws {
        try system.validate(window)
        let spaces = readSpaces()
        guard let source = spaces.first(where: { $0.managedID == window.sourceSpaceID }),
              source.kind == .desktop,
              try system.spaces(for: window.id) == [source.managedID] else { throw WindowMoveError.staleWindow }
        guard let target = spaces.first(where: { $0.id == destination.id && $0.managedID == destination.managedID }),
              target.kind == .desktop, target.displayID == source.displayID,
              target.managedID != source.managedID else { throw WindowMoveError.invalidDestination }
        try Task.checkCancellation()
        try system.move(window.id, to: target.managedID)
        // The private call may report success before the move lands, or do
        // nothing on an unsupported OS. Verify membership before following.
        for _ in 0..<20 {
            try system.validate(window)
            if try system.spaces(for: window.id) == [target.managedID] { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw WindowMoveError.refused
    }

    func focus(_ window: WindowSelection) throws { try system.focus(window) }
    func setFrame(_ frame: CGRect, of window: WindowSelection) throws { try system.setFrame(frame, of: window) }
}

/// Private SkyLight entry points are resolved at runtime so a missing symbol
/// disables this operation instead of preventing iDesk from starting.
/// The 14.5+ compatibility-workspace route is documented by Hammerspoon:
/// https://github.com/Hammerspoon/hammerspoon/blob/master/extensions/spaces/libspaces.m
@MainActor
private final class SkyLightWindowSystem: WindowMoveSystem {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias WindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias CopySpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias MoveWindows = @convention(c) (Int32, CFArray, UInt64) -> Void
    private typealias SetCompat = @convention(c) (Int32, UInt64, Int32) -> CGError
    private typealias SetWorkspace = @convention(c) (Int32, UnsafeMutablePointer<CGWindowID>, Int32, Int32) -> CGError

    private let connection: MainConnection? = SkyLightWindowSystem.symbol("SLSMainConnectionID")
    private let windowID: WindowID? = SkyLightWindowSystem.symbol("_AXUIElementGetWindow")
    private let copySpaces: CopySpaces? = SkyLightWindowSystem.symbol("SLSCopySpacesForWindows")
    private let moveWindows: MoveWindows? = SkyLightWindowSystem.symbol("SLSMoveWindowsToManagedSpace")
    private let setCompat: SetCompat? = SkyLightWindowSystem.symbol("SLSSpaceSetCompatID")
    private let setWorkspace: SetWorkspace? = SkyLightWindowSystem.symbol("SLSSetWindowListWorkspace")

    private static func symbol<T>(_ name: String) -> T? {
        guard let address = dlsym(dlopen(nil, RTLD_NOW), name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    /// Every question here waits for another app to answer, so the scan of
    /// all windows runs on this queue. On the main thread one frozen app
    /// would freeze iDesk's own windows with it.
    private static let scanQueue = DispatchQueue(label: "dev.idesk.window-scan", qos: .userInitiated)
    /// How long the scan waits for one answer.
    nonisolated private static let scanTimeout: Float = 0.2

    /// Asks about the focused window. Not the scan's queue: a scan in
    /// progress would make the menu's answer late.
    private static let focusQueue = DispatchQueue(label: "dev.idesk.focused-window", qos: .userInitiated)

    /// What the scan needs from an app, read on the main thread.
    private struct AppToScan: Sendable {
        let processID: pid_t
        let name: String
        let bundleID: String?
    }

    /// Set when the task waiting for a scan is cancelled.
    private final class ScanCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        Self.attribute(name, of: element)
    }

    nonisolated private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    nonisolated private static func checkWindow(_ element: AXUIElement, allowMinimized: Bool = false) throws {
        guard attribute(kAXSubroleAttribute, of: element) as? String == kAXStandardWindowSubrole,
              attribute("AXFullScreen", of: element) as? Bool != true,
              (allowMinimized || attribute(kAXMinimizedAttribute, of: element) as? Bool != true) else {
            throw WindowMoveError.unsupportedWindow
        }
    }

    func focusedWindow() throws -> (id: CGWindowID, processID: pid_t) {
        let (app, windowID) = try frontmostApp()
        return (try Self.focusedWindow(of: app, windowID: windowID, timeout: Self.scanTimeout), app)
    }

    func focusedWindowInBackground() async throws -> (id: CGWindowID, processID: pid_t) {
        // Which app is in front is read now, before anything can change it.
        let (app, windowID) = try frontmostApp()
        let id = try await withCheckedThrowingContinuation { continuation in
            Self.focusQueue.async {
                continuation.resume(with: Result { try Self.focusedWindow(of: app, windowID: windowID, timeout: 0.5) })
            }
        }
        return (id, app)
    }

    private func frontmostApp() throws -> (pid_t, WindowID) {
        guard AXIsProcessTrusted() else { throw WindowMoveError.needsPermission }
        guard let windowID else { throw WindowMoveError.unavailable }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw WindowMoveError.noWindow }
        return (app.processIdentifier, windowID)
    }

    nonisolated private static func focusedWindow(of processID: pid_t, windowID: WindowID, timeout: Float) throws -> CGWindowID {
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, timeout)
        guard let value = attribute(kAXFocusedWindowAttribute, of: application),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { throw WindowMoveError.noWindow }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        // A window does not take over its app's limit.
        AXUIElementSetMessagingTimeout(element, timeout)
        try checkWindow(element)
        var id: CGWindowID = 0
        guard windowID(element, &id) == .success, id != 0 else { throw WindowMoveError.noWindow }
        return id
    }

    func windows() async throws -> [WindowListEntry] {
        guard AXIsProcessTrusted() else { throw WindowMoveError.needsPermission }
        guard let windowID, connection != nil, copySpaces != nil else { throw WindowMoveError.unavailable }
        // Window IDs/order need no image capture. Read titles via Accessibility,
        // so the picker does not require Screen Recording permission.
        let visible = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let ids = visible.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        let order = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
        let apps = running.map {
            AppToScan(processID: $0.processIdentifier, name: $0.localizedName ?? String(localized: "Application"), bundleID: $0.bundleIdentifier)
        }
        let untitled = String(localized: "Untitled Window")
        let cancellation = ScanCancellation()
        var result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.scanQueue.async {
                    var found: [WindowListEntry] = []
                    for app in apps where !cancellation.isCancelled {
                        found += Self.windows(of: app, untitled: untitled, windowID: windowID)
                    }
                    continuation.resume(returning: found)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
        try Task.checkCancellation()
        let icons = Dictionary(running.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        for (pid, indices) in Dictionary(grouping: result.indices, by: { result[$0].processID }) {
            let icon = icons[pid]?.icon
            for index in indices { result[index].icon = icon }
        }
        return result.sorted { order[$0.id, default: .max] < order[$1.id, default: .max] }
    }

    /// The regular windows of one app. An app that stops answering is left
    /// at its first missed answer instead of being asked about every window.
    nonisolated private static func windows(of app: AppToScan, untitled: String, windowID: WindowID) -> [WindowListEntry] {
        let application = AXUIElementCreateApplication(app.processID)
        AXUIElementSetMessagingTimeout(application, scanTimeout)
        guard let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] else { return [] }
        let names = [kAXSubroleAttribute, "AXFullScreen", kAXMinimizedAttribute, kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute]
        var result: [WindowListEntry] = []
        for element in windows {
            // The app's timeout does not carry over to its windows, which
            // would otherwise wait for the much longer system default.
            AXUIElementSetMessagingTimeout(element, scanTimeout)
            var id: CGWindowID = 0
            guard windowID(element, &id) == .success, id != 0 else { continue }
            // One question for everything; an attribute the window does not
            // have comes back as an error value and fails its cast below.
            var copied: CFArray?
            let answer = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &copied)
            if answer == .cannotComplete { return result }
            guard answer == .success, let values = copied as? [AnyObject], values.count == names.count,
                  values[0] as? String == kAXStandardWindowSubrole, values[1] as? Bool != true else { continue }
            let title = (values[3] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            result.append(WindowListEntry(id: id, processID: app.processID, appName: app.name, title: title.isEmpty ? untitled : title,
                                          bundleID: app.bundleID, frame: frame(position: values[4], size: values[5]),
                                          isMinimized: values[2] as? Bool == true))
        }
        return result
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, of: element),
              let size = attribute(kAXSizeAttribute, of: element) else { return nil }
        return Self.frame(position: position, size: size)
    }

    nonisolated private static func frame(position: CFTypeRef, size: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    func setFrame(_ frame: CGRect, of window: WindowSelection) throws {
        guard frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0 else { throw WindowMoveError.unsupportedWindow }
        let element = try element(for: window)
        var point = frame.origin
        var size = frame.size
        guard let position = AXValueCreate(.cgPoint, &point), let dimensions = AXValueCreate(.cgSize, &size),
              AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, dimensions) == .success,
              AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position) == .success else {
            throw WindowMoveError.refused
        }
        guard let actual = self.frame(of: element),
              abs(actual.minX - frame.minX) <= 3, abs(actual.minY - frame.minY) <= 3,
              abs(actual.width - frame.width) <= 3, abs(actual.height - frame.height) <= 3 else {
            throw WorkspaceFeatureError(message: String(localized: "The app did not accept the requested window size or position."))
        }
    }

    private func element(for window: WindowSelection, allowMinimized: Bool = false) throws -> AXUIElement {
        guard AXIsProcessTrusted() else { throw WindowMoveError.needsPermission }
        guard let windowID else { throw WindowMoveError.unavailable }
        let app = AXUIElementCreateApplication(window.processID)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement],
              let element = windows.first(where: {
                  var id: CGWindowID = 0
                  return windowID($0, &id) == .success && id == window.id
              }) else { throw WindowMoveError.staleWindow }
        AXUIElementSetMessagingTimeout(element, 0.5)
        try Self.checkWindow(element, allowMinimized: allowMinimized)
        return element
    }

    func validate(_ window: WindowSelection) throws { _ = try element(for: window) }

    func spaces(for window: CGWindowID) throws -> [Int] {
        guard let connection, let copySpaces else { throw WindowMoveError.unavailable }
        guard let result = copySpaces(connection(), 0x7, [NSNumber(value: window)] as CFArray)?.takeRetainedValue()
                as? [NSNumber] else { throw WindowMoveError.staleWindow }
        return result.map(\.intValue)
    }

    func move(_ window: CGWindowID, to space: Int) throws {
        guard let connection, space > 0 else { throw WindowMoveError.unavailable }
        let cid = connection()
        if #available(macOS 14.5, *) {
            guard let setCompat, let setWorkspace else { throw WindowMoveError.unavailable }
            // Temporary workspace identity; restored even when the move fails.
            let workspace: Int32 = 0x6944534B // iDSK
            guard setCompat(cid, UInt64(space), workspace) == .success else { throw WindowMoveError.refused }
            var id = window
            let result = setWorkspace(cid, &id, 1, workspace)
            let cleanup = setCompat(cid, UInt64(space), 0)
            guard result == .success, cleanup == .success else { throw WindowMoveError.refused }
        } else {
            guard let moveWindows else { throw WindowMoveError.unavailable }
            moveWindows(cid, [NSNumber(value: window)] as CFArray, UInt64(space))
        }
    }

    func focus(_ window: WindowSelection) throws {
        let element = try element(for: window, allowMinimized: true)
        if attribute(kAXMinimizedAttribute, of: element) as? Bool == true {
            guard AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else { throw WindowMoveError.refused }
        }
        guard AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success,
              NSRunningApplication(processIdentifier: window.processID)?.activate(options: []) == true else {
            throw WindowMoveError.followFailed
        }
        _ = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
    }
}

@MainActor
extension WindowMoving {
    func captureFocusedWindowInBackground() async throws -> WindowSelection { try captureFocusedWindow() }
    func setFrame(_ frame: CGRect, of window: WindowSelection) throws { throw WindowMoveError.unavailable }
}

@MainActor
extension WindowMoveSystem {
    func focusedWindowInBackground() async throws -> (id: CGWindowID, processID: pid_t) { try focusedWindow() }
    func setFrame(_ frame: CGRect, of window: WindowSelection) throws { throw WindowMoveError.unavailable }
}
