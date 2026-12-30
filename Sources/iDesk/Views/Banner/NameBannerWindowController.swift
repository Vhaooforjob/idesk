import AppKit
import Combine
import SwiftUI

/// A click-through panel over the screen that shows the name banner while
/// its view model says it is presented.
@MainActor
final class NameBannerWindowController {
    private let panel: NSPanel
    private var cancellables: Set<AnyCancellable> = []

    init(viewModel: NameBannerViewModel) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        let host = NSHostingView(rootView: NameBannerView(viewModel: viewModel))
        host.sizingOptions = []
        panel.contentView = host

        viewModel.$screen
            .combineLatest(viewModel.$style)
            .sink { [weak self] screen, style in
                guard let self, let screen else { return }
                let frame = Self.frame(for: style, in: screen.visibleFrame)
                if self.panel.frame != frame { self.panel.setFrame(frame, display: false) }
            }
            .store(in: &cancellables)
        viewModel.$isPresented
            .removeDuplicates()
            .sink { [weak self] presented in
                if presented { self?.panel.orderFrontRegardless() } else { self?.panel.orderOut(nil) }
            }
            .store(in: &cancellables)
    }

    /// Only as large as the banner with its swing and shadow. A see-through
    /// panel over the whole screen makes the window server blend all of it
    /// while the desktop just arrived on is still drawing.
    static func frame(for style: NameBannerStyle, in visible: NSRect) -> NSRect {
        let width = min(720, visible.width)
        let height = min(style == .pill ? 220 : 320, visible.height)
        let y = style == .pill ? visible.maxY - visible.height * 0.42 - height / 2 : visible.maxY - height
        return NSRect(x: visible.midX - width / 2, y: y, width: width, height: height)
    }
}
