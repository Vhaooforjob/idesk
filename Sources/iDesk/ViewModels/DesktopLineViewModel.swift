import AppKit
import Combine

/// The state of the Desktop Line: which desktops hang, how they look and
/// move, and whether the line is down. Its window and views read it and
/// send intents back.
@MainActor
final class DesktopLineViewModel: ObservableObject {
    struct Celebration: Equatable {
        var id = ""
        var tick = 0
    }

    @Published private(set) var items: [HangingDesktop] = []
    @Published private(set) var look = LineLook()
    @Published private(set) var visibility: LineVisibility = .onHover
    /// Whether the line has slid down into view.
    @Published private(set) var isRevealed = false
    /// Counts puffs of wind: every card swings a little on each.
    @Published private(set) var gust = 0
    /// The card that should play the switch effect.
    @Published private(set) var celebration = Celebration()
    @Published var pressedID: String?

    /// Card frames in panel coordinates, reported by the views. The panel
    /// only catches clicks over cards and lets the rest through.
    var hitRects: [String: CGRect] = [:] {
        didSet { if hitRects != oldValue { onHitRectsChange?() } }
    }
    var onHitRectsChange: (() -> Void)?
    @Published private(set) var isRenderingEnabled = true

    /// The Settings preview: always down, sample desktops, and clicks only
    /// play the effect.
    let isPreview: Bool
    /// The shortcut or the menu asked to show or hide the line.
    let toggleRequests = PassthroughSubject<Void, Never>()
    /// The active Space changed: the window checks for full screen apps.
    let spaceChanges = PassthroughSubject<Void, Never>()

    private let desktops: DesktopsViewModel?
    private var screen: NSScreen?
    private var gustTimer: Timer?
    private var refreshing: Task<Void, Never>?
    /// How long the line takes to come down and settle.
    private static let slideTime = Duration.milliseconds(700)
    private var cancellables: Set<AnyCancellable> = []

    init(desktops: DesktopsViewModel) {
        self.desktops = desktops
        isPreview = false
        let settings = desktops.settings
        look = LineLook(settings)
        visibility = settings.visibility

        desktops.changes
            .sink { [weak self] in self?.rebuild() }
            .store(in: &cancellables)
        desktops.settingsChanges
            .sink { [weak self] value in self?.apply(value) }
            .store(in: &cancellables)
        desktops.highlights
            .sink { [weak self] id in self?.celebrate(id) }
            .store(in: &cancellables)
        desktops.arrivals
            .sink { [weak self] _ in
                self?.rebuild()
                self?.spaceChanges.send()
            }
            .store(in: &cancellables)
    }

    deinit {
        gustTimer?.invalidate()
        refreshing?.cancel()
    }

    /// A line of sample desktops that follows the look in the settings.
    init(preview items: [HangingDesktop], settings: AnyPublisher<AppSettings, Never>) {
        desktops = nil
        isPreview = true
        self.items = items
        settings
            .map { LineLook($0) }
            .removeDuplicates()
            .sink { [weak self] in self?.look = $0 }
            .store(in: &cancellables)
    }

    private func apply(_ settings: AppSettings) {
        let newLook = LineLook(settings)
        if newLook != look { look = newLook }
        if settings.visibility != visibility { visibility = settings.visibility }
        scheduleGust()
    }

    // MARK: Intents from the cards

    func select(_ space: DesktopSpace) {
        guard let desktops else { return celebrate(space.id) }
        desktops.go(to: space)
    }

    func rename(_ space: DesktopSpace) {
        guard let desktops else { return celebrate(space.id) }
        desktops.rename(space)
    }

    func windowMoveAction(to space: DesktopSpace) -> (() -> Void)? {
        guard let desktops else { return nil }
        let selection = desktops.captureWindowForMove()
        guard desktops.windowMoveDestinations(for: selection).contains(where: { $0.id == space.id }) else { return nil }
        return { Task { await desktops.moveWindow(selection, to: space) } }
    }

    func moveWindow(to space: DesktopSpace) {
        guard let desktops else { return }
        let selection = desktops.captureWindowForMove()
        Task { await desktops.moveWindow(selection, to: space) }
    }

    func showWindows(on space: DesktopSpace) { desktops?.showWindows?(space.id) }
    func dropWindows(_ selections: [WindowSelection], on space: DesktopSpace) {
        guard let desktops else { return }
        Task { await desktops.moveWindows(selections, to: space, follow: desktops.settings.followMovedWindow); await desktops.refreshWindowMetadata() }
    }

    func resetName(_ space: DesktopSpace) {
        desktops?.resetName(space)
    }

    func canDelete(_ space: DesktopSpace) -> Bool {
        desktops?.canDelete(space) ?? false
    }

    func delete(_ space: DesktopSpace) {
        guard let desktops else { return }
        Task { await desktops.delete(space) }
    }

    /// Adds a desktop on the display the line hangs on.
    func addDesktop() {
        guard let desktops else { return }
        Task { await desktops.addDesktop(onDisplay: items.first?.space.displayID) }
    }

    // MARK: Intents from the menu, shortcuts and Settings

    func toggle() {
        toggleRequests.send()
    }

    func blow() {
        gust += 1
    }

    func celebrate(_ id: String) {
        celebration = Celebration(id: id, tick: celebration.tick + 1)
    }

    /// Plays the switch effect on a sample card other than the current one.
    func playEffect() {
        if let item = items.filter({ !$0.space.isCurrent }).randomElement() ?? items.first { celebrate(item.id) }
    }

    // MARK: Intents from the window

    /// The line is about to come down on a screen: hang that screen's
    /// desktops, and once it hangs still refresh the picture of the one
    /// showing and the window counts. A screenshot during the slide makes it
    /// stutter, and a pointer just passing the menu bar needs neither.
    func prepare(for screen: NSScreen) {
        self.screen = screen
        rebuild()
        refreshing?.cancel()
        refreshing = Task { [weak self] in
            try? await Task.sleep(for: Self.slideTime)
            guard !Task.isCancelled, let self, self.isRevealed else { return }
            self.desktops?.refreshPreview(on: screen)
            await self.desktops?.refreshWindowMetadata()
        }
    }

    func setRevealed(_ revealed: Bool) {
        guard revealed != isRevealed else { return }
        isRevealed = revealed
        scheduleGust()
    }

    func setRenderingEnabled(_ enabled: Bool) {
        guard enabled != isRenderingEnabled else { return }
        isRenderingEnabled = enabled
        scheduleGust()
    }

    func isFullScreen(_ screen: NSScreen) -> Bool {
        desktops?.currentSpace(on: screen)?.kind == .fullScreen
    }

    // MARK: Private

    private func rebuild() {
        guard let desktops, let screen = screen ?? SpaceService.screenUnderPointer else { return }
        let fresh = desktops.hangingDesktops(on: screen)
        if fresh != items { items = fresh }
    }

    /// Windy days have gusts: every few seconds the whole line swings.
    private func scheduleGust() {
        gustTimer?.invalidate()
        gustTimer = nil
        guard !isPreview, isRevealed, isRenderingEnabled, look.sway == .windy else { return }
        let timer = Timer(timeInterval: .random(in: 3.5...7), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isRevealed && self.look.sway == .windy { self.blow() }
                self.scheduleGust()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        gustTimer = timer
    }
}
