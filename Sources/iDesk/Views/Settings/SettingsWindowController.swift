import AppKit
import SwiftUI

/// The Settings window, created on first use and kept for later.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let makeViewModel: () -> SettingsViewModel
    private var window: NSWindow?
    private var viewModel: SettingsViewModel?

    init(makeViewModel: @escaping () -> SettingsViewModel) {
        self.makeViewModel = makeViewModel
        super.init()
    }

    func show() {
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
        viewModel?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        updatePreviewVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        viewModel?.preview.setRenderingEnabled(false)
        viewModel?.tuning?.setWatching(.settings, false)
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
