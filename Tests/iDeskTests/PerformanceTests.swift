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
}
