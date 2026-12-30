import AppKit
import Combine
import SwiftUI

/// Hosts the Desktop Line in a transparent panel under the menu bar and
/// decides, from the pointer, when it comes down. On hover it waits above
/// the top edge and slides down when the pointer rests in the menu bar;
/// Always Show keeps it down; Only with Shortcut keeps it up until the
/// shortcut asks for it. It never hangs across a full screen app.
/// Adapted from iSnap's Capture Line (Tendedero, MIT, see DesktopLineView.swift).
@MainActor
final class DesktopLineWindowController {
    private let viewModel: DesktopLineViewModel
    private let panel: DesktopLinePanel
    private var dwellTimer: Timer?
    private var pointerMonitors: [Any] = []
    private var pointerUpdate: DispatchWorkItem?
    private var clickMonitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []

    /// Opened on purpose: it stays down until the pointer has visited it and
    /// left, or the shortcut is pressed again.
    private var isPinned = false
    private var hotZoneSince: Date?
    private var awaySince: Date?
    /// After a click in the menu bar the line stays up until the pointer
    /// leaves it, so it never comes down over an open menu.
    private var menuBarSuppressed = false
    /// Always Show: hidden on purpose with the shortcut or the menu.
    private var hiddenByUser = false
    private var isPresent = false
    private var panelRemoval: DispatchWorkItem?

    private static let revealDelay: TimeInterval = 0.25
    private static let retractDelay: TimeInterval = 0.5
    /// A little more than the slide-up animation takes.
    private static let slideUpTime: TimeInterval = 0.35

    init(viewModel: DesktopLineViewModel) {
        self.viewModel = viewModel
        let host = NSHostingView(rootView: DesktopLineView(viewModel: viewModel))
        host.sizingOptions = []
        panel = DesktopLinePanel(content: host)
    }

    private var visibility: LineVisibility { viewModel.visibility }

    func start() {
        panel.place(on: SpaceService.screenUnderPointer)
        viewModel.$visibility
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] visibility in self?.visibilityChanged(to: visibility) }
            .store(in: &cancellables)
        viewModel.toggleRequests
            .sink { [weak self] in self?.toggle() }
            .store(in: &cancellables)
        viewModel.spaceChanges
            .sink { [weak self] in
                self?.refreshPresence()
                self?.tick()
            }
            .store(in: &cancellables)
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.panel.place(on: self?.panel.screen)
                self?.refreshPresence()
                self?.tick()
            }
        })
        updateMonitors()
        viewModel.onHitRectsChange = { [weak self] in
            guard let self, self.viewModel.isRevealed else { return }
            self.updateMousePassThrough(NSEvent.mouseLocation)
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Let the card's menu handler finish clearing its busy flag first.
            DispatchQueue.main.async { self?.tick() }
        })
        refreshPresence()
        tick()
    }

    deinit {
        dwellTimer?.invalidate()
        pointerUpdate?.cancel()
        panelRemoval?.cancel()
        for monitor in pointerMonitors + clickMonitors { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func visibilityChanged(to visibility: LineVisibility) {
        hiddenByUser = false
        isPinned = false
        hotZoneSince = nil
        awaySince = nil
        if visibility != .always { setRevealed(false) }
        // @Published sends before visibility has been stored.
        DispatchQueue.main.async { [weak self] in
            self?.updateMonitors()
            self?.tick()
        }
    }

    /// The shortcut or the menu: down if up, up if down.
    private func toggle() {
        if viewModel.isRevealed {
            hiddenByUser = true
            setRevealed(false)
        } else {
            hiddenByUser = false
            reveal(on: SpaceService.screenUnderPointer, pinned: true)
        }
    }

    // MARK: Showing and hiding

    /// The panel stays away over full screen apps.
    private func refreshPresence() {
        let blocked = panel.screen.map(viewModel.isFullScreen) ?? false
        if blocked {
            guard isPresent else { return }
            isPresent = false
            setRevealed(false)
        } else {
            isPresent = true
        }
    }

    /// The panel is only on screen while the line is down. Left there empty
    /// it would still be a see-through layer over every app, which the
    /// window server blends with whatever plays underneath, video included.
    private func updatePanel(revealed: Bool) {
        panelRemoval?.cancel()
        panelRemoval = nil
        if revealed {
            if !panel.isVisible { panel.orderFrontRegardless() }
        } else if panel.isVisible {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.viewModel.isRevealed else { return }
                self.panel.orderOut(nil)
            }
            panelRemoval = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideUpTime, execute: work)
        }
    }

    private func reveal(on screen: NSScreen?, pinned: Bool) {
        guard let screen else { return }
        if panel.screen != screen { panel.place(on: screen) }
        refreshPresence()
        guard isPresent else { return }
        viewModel.prepare(for: screen)
        if pinned { isPinned = true }
        awaySince = nil
        setRevealed(true)
    }

    private func setRevealed(_ revealed: Bool) {
        updatePanel(revealed: revealed)
        viewModel.setRevealed(revealed)
        updateMonitors()
        hotZoneSince = nil
        awaySince = nil
        dwellTimer?.invalidate()
        dwellTimer = nil
        if !revealed {
            isPinned = false
            panel.ignoresMouseEvents = true
        }
    }

    // MARK: Pointer

    /// The menu bar strip at the top of a screen. With an auto-hiding menu
    /// bar the visible frame reaches the top, so the system thickness is used.
    private static func menuBarBand(of screen: NSScreen) -> NSRect {
        var height = screen.frame.maxY - screen.visibleFrame.maxY
        if height < 1 { height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top) }
        return NSRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height)
    }

    /// Whether the pointer decides anything now: it brings the line down
    /// from the menu bar, or moves over a line that is down.
    var isWatchingPointer: Bool { !pointerMonitors.isEmpty }

    /// macOS wakes iDesk for every movement it watches, in any app. A line
    /// that only a shortcut brings down has no use for them until then.
    private func updateMonitors() {
        let needed = visibility == .onHover || viewModel.isRevealed
        guard needed != isWatchingPointer else { return }
        if needed {
            watchClicks()
            watchPointer()
        } else {
            for monitor in pointerMonitors + clickMonitors { NSEvent.removeMonitor(monitor) }
            pointerMonitors = []
            clickMonitors = []
            menuBarSuppressed = false
        }
    }

    /// A click anywhere but on a card puts the line away.
    private func watchClicks() {
        let handler: () -> Void = { [weak self] in
            guard let self else { return }
            defer { self.tick() }
            let point = NSEvent.mouseLocation
            let inMenuBar = NSScreen.screens.contains { NSMouseInRect(point, Self.menuBarBand(of: $0), false) }
            guard self.visibility != .always else { return }
            if inMenuBar {
                self.menuBarSuppressed = true
                self.hotZoneSince = nil
            }
            guard self.viewModel.isRevealed, !CardClickView.isShowingMenu, inMenuBar || !self.isOverCard(point) else { return }
            self.setRevealed(false)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { _ in
            MainActor.assumeIsolated { handler() }
        }) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { event in
            MainActor.assumeIsolated { handler() }
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    /// Mouse movement drives hit testing; a one-shot timer only runs while
    /// waiting to reveal/retract. A stationary pointer causes no polling.
    private func watchPointer() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                                             .otherMouseDragged, .leftMouseUp, .rightMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePointerUpdate() }
        }) { pointerMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.schedulePointerUpdate() }
            return event
        }) { pointerMonitors.append(local) }
    }

    private func schedulePointerUpdate() {
        // Coalesce high-frequency mouse/trackpad events; no work is scheduled
        // after the last event. Deferring also lets mouse-up handlers finish.
        guard pointerUpdate == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pointerUpdate = nil
            self?.tick()
        }
        pointerUpdate = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0, execute: work)
    }

    private func scheduleDwellCheck() {
        let deadline = hotZoneSince.map { $0.addingTimeInterval(Self.revealDelay) }
            ?? awaySince.map { $0.addingTimeInterval(Self.retractDelay) }
        guard let deadline else {
            dwellTimer?.invalidate()
            dwellTimer = nil
            return
        }
        // Mouse events must not keep postponing an existing dwell deadline.
        guard dwellTimer?.fireDate != deadline else { return }
        dwellTimer?.invalidate()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dwellTimer = timer
    }

    private func tick() {
        defer { scheduleDwellCheck() }
        let mouse = NSEvent.mouseLocation
        let now = Date()
        let screenUnderPointer = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        let inMenuBar = screenUnderPointer.map { NSMouseInRect(mouse, Self.menuBarBand(of: $0), false) } ?? false
        if !inMenuBar { menuBarSuppressed = false }

        if visibility == .always {
            if !viewModel.isRevealed {
                if !hiddenByUser, !(panel.screen.map(viewModel.isFullScreen) ?? false) { reveal(on: panel.screen, pinned: false) }
                return
            }
            updateMousePassThrough(mouse)
            return
        }

        guard viewModel.isRevealed else {
            // Resting in the menu bar brings the line down on that screen.
            if visibility == .onHover, let screen = screenUnderPointer, inMenuBar, !menuBarSuppressed,
               !viewModel.isFullScreen(screen) {
                let since = hotZoneSince ?? now
                hotZoneSince = since
                if now.timeIntervalSince(since) >= Self.revealDelay {
                    hotZoneSince = nil
                    reveal(on: screen, pinned: false)
                }
            } else {
                hotZoneSince = nil
            }
            return
        }

        updateMousePassThrough(mouse)

        // The line's zone runs from its lowest point up to the top of the
        // screen, menu bar included, so moving up never hides it.
        var zone = panel.frame
        if let screen = panel.screen { zone.size.height = screen.frame.maxY - zone.minY }
        let inside = NSMouseInRect(mouse, zone, false)
        if inside && isPinned { isPinned = false }

        let busy = isPinned || WindowDragSession.shared.isDragging || CardClickView.isShowingMenu || viewModel.pressedID != nil
        if inside || busy {
            awaySince = nil
        } else {
            let since = awaySince ?? now
            awaySince = since
            if now.timeIntervalSince(since) >= Self.retractDelay {
                awaySince = nil
                setRevealed(false)
            }
        }
    }

    private func isOverCard(_ mouse: NSPoint) -> Bool {
        guard isPresent else { return false }
        let local = panel.convertPoint(fromScreen: mouse)
        let flipped = CGPoint(x: local.x, y: panel.frame.height - local.y)
        if viewModel.isRevealed && viewModel.look.layout != .fit {
            return CGRect(x: 0, y: 0, width: panel.frame.width, height: panel.frame.height).contains(flipped)
        }
        return viewModel.hitRects.values.contains { $0.insetBy(dx: -4, dy: -4).contains(flipped) }
    }

    /// The panel spans the whole screen width, so it only takes the mouse
    /// while the pointer is over a card. Everywhere else clicks go through.
    private func updateMousePassThrough(_ mouse: NSPoint) {
        let overCard = isOverCard(mouse)
        if panel.ignoresMouseEvents == overCard { panel.ignoresMouseEvents = !overCard }
    }
}

/// A transparent strip along the top of the screen that floats over every
/// app and every Space, never takes focus, and lets clicks through
/// everywhere except over the cards.
private final class DesktopLinePanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        canHide = false
        isMovable = false
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = true
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func place(on screen: NSScreen?) {
        guard let visible = (screen ?? SpaceService.screenUnderPointer)?.visibleFrame else { return }
        let target = NSRect(
            x: visible.minX,
            y: visible.maxY - LineLayout.panelHeight,
            width: visible.width,
            height: LineLayout.panelHeight
        )
        if frame != target { setFrame(target, display: true) }
    }
}
