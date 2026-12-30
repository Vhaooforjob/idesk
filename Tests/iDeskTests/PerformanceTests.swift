import AppKit
import Combine
import XCTest
@testable import iDesk

/// Guards against work coming back that nobody can see.
@MainActor
final class PerformanceTests: XCTestCase {
    private var folder: URL!
    private var cancellables: Set<AnyCancellable> = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("iDeskPerf-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeSettings() -> (SettingsStore, SettingsViewModel, [DesktopSpace]) {
        let spaces = (1...3).map {
            DesktopSpace(id: "S\($0)", managedID: $0, displayID: "A", kind: .desktop, position: $0 - 1, number: $0, ownerName: nil, isCurrent: $0 == 1)
        }
        let store = SettingsStore(fileURL: folder.appendingPathComponent("settings.json"))
        let service = SpaceService(read: { spaces })
        service.reload()
        let desktops = DesktopsViewModel(spaceService: service, thumbnailStore: ThumbnailStore(folder: folder.appendingPathComponent("t")),
                                         settingsStore: store, switcher: SpaceSwitcher(spaces: service),
                                         desktopManager: FakeDesktopManager(), dialogs: FakeDialogs())
        let displays = DisplaysViewModel(service: FakeDisplayService(), dialogs: FakeDialogs())
        return (store, SettingsViewModel(settingsStore: store, desktops: desktops, screens: displays), spaces)
    }

    func testTypingANameDoesNotRebuildTheDesktopList() async throws {
        let (store, model, spaces) = makeSettings()
        try await Task.sleep(for: .milliseconds(50))
        var rebuilds = 0
        model.$desktopGroups.dropFirst().sink { _ in rebuilds += 1 }.store(in: &cancellables)
        for name in ["W", "Wo", "Work"] { model.setCustomName(name, for: spaces[1]) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.value.names["S2"], "Work")
        XCTAssertEqual(rebuilds, 0)
    }

    func testRowsKnowWhichDesktopsCanBeDeleted() {
        let (_, model, _) = makeSettings()
        XCTAssertEqual(model.desktopGroups.first?.rows.map(\.canDelete), [false, true, true])
    }

    func testOnlyTheSelectedSettingsTabIsInTheWindow() {
        let (_, model, _) = makeSettings()
        let tabs = SettingsTabViewController(viewModel: model)
        XCTAssertEqual(tabs.tabViewItems.count, 7)
        _ = tabs.view
        for index in tabs.tabViewItems.indices {
            tabs.selectedTabViewItemIndex = index
            let shown = tabs.tabViewItems.indices.filter { tabs.tabViewItems[$0].viewController?.view.superview != nil }
            XCTAssertEqual(shown, [index])
        }
    }

    func testClocksTickTogetherAndStopWhenPaused() {
        let clock = LineClock(interval: 1.0 / 15, isPaused: false)
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let first = Array(clock.entries(from: start, mode: .normal).prefix(4))
        let second = Array(clock.entries(from: start.addingTimeInterval(0.01), mode: .normal).prefix(4))
        XCTAssertEqual(first, second)
        XCTAssertEqual(first[1].timeIntervalSince(first[0]), 1.0 / 15, accuracy: 0.0001)
        XCTAssertEqual(Array(LineClock(interval: 1.0 / 15, isPaused: true).entries(from: start, mode: .normal)), [start])
    }

    func testTheBannerPanelCoversOnlyTheBanner() {
        let screen = NSRect(x: 100, y: 50, width: 1920, height: 1040)
        let sign = NameBannerWindowController.frame(for: .hangingSign, in: screen)
        XCTAssertEqual(sign.maxY, screen.maxY)
        XCTAssertEqual(sign.midX, screen.midX)
        let pill = NameBannerWindowController.frame(for: .pill, in: screen)
        XCTAssertEqual(pill.midY, screen.maxY - screen.height * 0.42, accuracy: 0.5)
        for frame in [sign, pill] {
            XCTAssertTrue(screen.contains(frame))
            XCTAssertLessThan(frame.width * frame.height, screen.width * screen.height / 6)
        }
        let small = NSRect(x: 0, y: 0, width: 640, height: 300)
        XCTAssertTrue(small.contains(NameBannerWindowController.frame(for: .hangingSign, in: small)))
    }

    /// Titles change all the time; a window opened meanwhile must not wait.
    func testANewWindowIsNotHeldUpByTitleChanges() async throws {
        let observer = WindowEventObserver()
        var scans = 0
        observer.onChange = { scans += 1 }
        observer.start()
        for _ in 0..<5 { observer.changed(isNewWindow: false) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(scans, 0)
        observer.changed(isNewWindow: true)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(scans, 1)
        observer.stop()
    }

    func testSettingsIsLetGoAfterItCloses() async throws {
        weak var released: SettingsViewModel?
        let controller = SettingsWindowController(keptAfterClosing: .milliseconds(100)) { [unowned self] in
            let model = self.makeSettings().1
            released = model
            return model
        }
        let closing = Notification(name: NSWindow.willCloseNotification)
        controller.load()
        controller.windowWillClose(closing)
        controller.load()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(controller.isLoaded, "opened again in time, so it stays")
        XCTAssertNotNil(released)
        controller.windowWillClose(closing)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(controller.isLoaded)
        XCTAssertNil(released)
    }

    // MARK: Menu

    /// An app in front that takes its time to answer, like a browser in a call.
    private final class SlowMover: WindowMoving {
        var asksInBackground = 0
        func availableWindows() async throws -> [WindowCandidate] { [] }
        func captureFocusedWindow() throws -> WindowSelection {
            XCTFail("Opening the menu must not wait for the app in front")
            throw WindowMoveError.noWindow
        }
        func captureFocusedWindowInBackground() async throws -> WindowSelection {
            asksInBackground += 1
            try await Task.sleep(for: .milliseconds(150))
            return WindowSelection(id: 7, processID: 1, sourceSpaceID: 1)
        }
        func move(_ window: WindowSelection, to destination: DesktopSpace) async throws {}
        func focus(_ window: WindowSelection) throws {}
    }

    private func makeMenu(mover: WindowMoving) -> (MenuBarController, MenuBarViewModel) {
        let spaces = (1...3).map {
            DesktopSpace(id: "S\($0)", managedID: $0, displayID: "A", kind: .desktop, position: $0 - 1, number: $0, ownerName: nil, isCurrent: $0 == 1)
        }
        let store = SettingsStore(fileURL: folder.appendingPathComponent("settings.json"))
        let service = SpaceService(read: { spaces })
        service.reload()
        let dialogs = FakeDialogs()
        let desktops = DesktopsViewModel(spaceService: service, thumbnailStore: ThumbnailStore(folder: folder.appendingPathComponent("t")),
                                         settingsStore: store, switcher: SpaceSwitcher(spaces: service),
                                         desktopManager: FakeDesktopManager(), dialogs: dialogs, windowMover: mover)
        let model = MenuBarViewModel(desktops: desktops, line: DesktopLineViewModel(desktops: desktops),
                                     displays: DisplaysViewModel(service: FakeDisplayService(), dialogs: dialogs),
                                     settingsStore: store, dialogs: dialogs)
        return (MenuBarController(viewModel: model, openSettings: {}, openWindowPicker: {}, openDesktopSearch: {}), model)
    }

    func testTheMenuOpensWithoutWaitingForTheAppInFront() async {
        let mover = SlowMover()
        let (controller, model) = makeMenu(mover: mover)
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        XCTAssertGreaterThan(menu.numberOfItems, 0)
        _ = await model.windowCapture?.value
        XCTAssertEqual(mover.asksInBackground, 1)
        XCTAssertEqual(model.moveWindowGroup.choices.count, 2)
    }

    func testSubmenusAreEmptyUntilTheyOpen() {
        let (controller, _) = makeMenu(mover: SlowMover())
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        let submenus = menu.items.compactMap(\.submenu)
        XCTAssertGreaterThanOrEqual(submenus.count, 2)
        XCTAssertLessThanOrEqual(submenus.count, 3)
        for submenu in submenus {
            XCTAssertEqual(submenu.numberOfItems, 0)
            submenu.delegate?.menuNeedsUpdate?(submenu)
            let filled = submenu.numberOfItems
            XCTAssertGreaterThan(filled, 0)
            submenu.delegate?.menuNeedsUpdate?(submenu)
            XCTAssertEqual(submenu.numberOfItems, filled, "opening it again must not repeat its rows")
        }
    }

    func testThePointerIsOnlyWatchedWhenItCanMoveTheLine() async throws {
        let (store, _, _) = makeSettings()
        store.value.visibility = .hidden
        let service = SpaceService(read: { [] })
        let desktops = DesktopsViewModel(spaceService: service, thumbnailStore: ThumbnailStore(folder: folder.appendingPathComponent("t")),
                                         settingsStore: store, switcher: SpaceSwitcher(spaces: service),
                                         desktopManager: FakeDesktopManager(), dialogs: FakeDialogs())
        let controller = DesktopLineWindowController(viewModel: DesktopLineViewModel(desktops: desktops))
        controller.start()
        XCTAssertFalse(controller.isWatchingPointer)
        store.value.visibility = .onHover
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(controller.isWatchingPointer)
        store.value.visibility = .hidden
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(controller.isWatchingPointer)
    }
}
