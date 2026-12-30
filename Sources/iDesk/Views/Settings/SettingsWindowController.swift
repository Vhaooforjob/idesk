import AppKit
import SwiftUI

/// The Settings window, created when it is needed and let go a minute after
/// it closes: its seven tabs hold tens of megabytes, and follow every change
/// to the desktops for as long as they exist.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let makeViewModel: () -> SettingsViewModel
    private var window: NSWindow?
    private var viewModel: SettingsViewModel?
    private var release: Task<Void, Never>?
    private let keptAfterClosing: Duration
    var isLoaded: Bool { window != nil }

    init(keptAfterClosing: Duration = .seconds(60), makeViewModel: @escaping () -> SettingsViewModel) {
        self.keptAfterClosing = keptAfterClosing
        self.makeViewModel = makeViewModel
        super.init()
    }

    func show() {
        load()
        viewModel?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        updatePreviewVisibility()
    }

    /// Builds the window without showing it.
    func load() {
        release?.cancel()
        release = nil
        if window == nil {
            let viewModel = makeViewModel()
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = SettingsTabViewController(viewModel: viewModel)
            // After the content, which would bring its own title along.
            window.title = String(localized: "iDesk Settings")
            window.contentMinSize = NSSize(width: 712, height: 552)
            window.setContentSize(NSSize(width: 720, height: 560))
            window.center()
            self.viewModel = viewModel
            self.window = window
        }
    }

    func windowWillClose(_ notification: Notification) {
        viewModel?.preview.setRenderingEnabled(false)
        viewModel?.tuning?.setWatching(.settings, false)
        release?.cancel()
        release = Task { [weak self, keptAfterClosing] in
            do { try await Task.sleep(for: keptAfterClosing) } catch { return }
            guard let self, self.window?.isVisible != true else { return }
            self.window?.delegate = nil
            self.window?.contentViewController = nil
            self.window = nil
            self.viewModel = nil
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updatePreviewVisibility()
    }

    private func updatePreviewVisibility() {
        let visible = window?.occlusionState.contains(.visible) == true
        viewModel?.preview.setRenderingEnabled(visible)
        // The screens are read again while the window is in view, so it
        // follows changes made with the screen's own buttons.
        viewModel?.tuning?.setWatching(.settings, visible)
    }
}
