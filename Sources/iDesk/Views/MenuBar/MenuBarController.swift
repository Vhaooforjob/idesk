import AppKit
import Combine

/// The menu bar item: an icon with the current desktop's name, and a short
/// menu rebuilt from its view model each time it opens. Submenus are built
/// when they open. How things look is chosen in Settings, not here.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let viewModel: MenuBarViewModel
    private let openSettings: () -> Void
    private let openWindowPicker: () -> Void
    private let openDesktopSearch: () -> Void
    private let statusItem: NSStatusItem
    private var cancellables: Set<AnyCancellable> = []
    /// The rows of the open Screens menu, so they can follow changes while
    /// it is open.
    private var sliders: [CGDirectDisplayID: MenuSliderView] = [:]
    /// Kept between openings: making sliders and drawing them for the first
    /// time is what a menu can be seen to wait for.
    private var sliderRows: [String: MenuSliderView] = [:]
    private var presetItems: [CGDirectDisplayID: [Int: NSMenuItem]] = [:]
    private weak var nightShiftItem: NSMenuItem?

    init(viewModel: MenuBarViewModel, openSettings: @escaping () -> Void, openWindowPicker: @escaping () -> Void, openDesktopSearch: @escaping () -> Void) {
        self.openDesktopSearch = openDesktopSearch
        self.viewModel = viewModel
        self.openSettings = openSettings
        self.openWindowPicker = openWindowPicker
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        viewModel.$appearance.sink { [weak self] appearance in
            guard let button = self?.statusItem.button else { return }
            Self.configureIcon(of: button, symbol: appearance.symbol)
        }.store(in: &cancellables)
        viewModel.tuning?.$screens
            .sink { [weak self] screens in self?.follow(screens) }
            .store(in: &cancellables)
        viewModel.tuning?.$nightShift
            .sink { [weak self] status in self?.nightShiftItem?.state = status?.isOn == true ? .on : .off }
            .store(in: &cancellables)
        viewModel.$title
            .combineLatest(viewModel.$currentName)
            .sink { [weak self] title, name in self?.show(title, name: name) }
            .store(in: &cancellables)
    }

    /// The icon is a template and the button is never tinted, so the status
    /// bar picks a legible foreground for its background and highlight
    /// state, for the icon and for the desktop name beside it. A desktop's
    /// own color is shown inside iDesk's views, not here.
    static func configureIcon(of button: NSButton, symbol: String) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "iDesk")
        image?.isTemplate = true
        button.image = image
        button.contentTintColor = nil
    }

    /// Shows the title cut to fit, with the full desktop name as tooltip
    /// and as the VoiceOver label.
    static func configureTitle(of button: NSButton, title: String, name: String) {
        let shown = MenuBarViewModel.shortened(title)
        button.title = shown.isEmpty ? "" : " \(shown)"
        button.imagePosition = shown.isEmpty ? .imageOnly : .imageLeading
        button.toolTip = name.isEmpty ? nil : name
        button.setAccessibilityLabel(name.isEmpty ? "iDesk" : "iDesk, \(name)")
    }

    private func show(_ title: String, name: String) {
        guard let button = statusItem.button else { return }
        Self.configureTitle(of: button, title: title, name: name)
    }

    private func follow(_ screens: [ScreenTuningViewModel.Screen]) {
        for screen in screens {
            sliders[screen.id]?.show(screen.brightness)
            for (value, item) in presetItems[screen.id] ?? [:] { item.state = value == screen.colorPreset ? .on : .off }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        viewModel.refresh()
        menu.removeAllItems()

        let sections = viewModel.sections
        for (index, section) in sections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            if let title = section.title { menu.addItem(header(title)) }
            for entry in section.entries {
                let space = entry.space
                let item = LineMenuItem(entry.title) { [weak self] in self?.viewModel.go(to: space) }
                item.showShortcut(viewModel.desktopShortcut(space))
                item.state = space.isCurrent ? .on : .off
                let appearance = viewModel.appearance(for: space)
                item.image = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [NSColor(appearance.color.color)]))
                menu.addItem(item)
            }
        }
        if sections.isEmpty {
            menu.addItem(header(String(localized: "No desktops found")))
        }

        menu.autoenablesItems = false
        menu.addItem(.separator())
        let search = LineMenuItem(String(localized: "Command Palette")) { [weak self] in self?.openDesktopSearch() }
        search.showShortcut(viewModel.searchShortcut)
        menu.addItem(search)
        let picker = LineMenuItem(String(localized: "Find and Move Windows…")) { [weak self] in self?.openWindowPicker() }
        picker.showShortcut(viewModel.moveWindowShortcut)
        menu.addItem(picker)

        menu.addItem(.separator())
        menu.addItem(groupItem(String(localized: "Desktop Actions"), menu: LazyMenu { [weak self] in self?.fillDesktopActions($0) }))
        let tuning = viewModel.tuning.flatMap { $0.screens.isEmpty && !$0.hasNightShift ? nil : $0 }
        if tuning != nil || viewModel.screenGroups != nil {
            let screens = LazyMenu { [weak self] in self?.fillScreens($0) }
            screens.onVisibilityChange = { [weak self] in self?.viewModel.screensMenuVisibilityChanged(isOpen: $0) }
            menu.addItem(groupItem(String(localized: "Screens"), menu: screens))
        }
        menu.addItem(groupItem(String(localized: "Presets"), menu: LazyMenu { [weak self] in self?.fillPresets($0) }))
        if viewModel.needsSwitchingPermission {
            menu.addItem(LineMenuItem(String(localized: "Allow Switching Desktops…")) { [weak self] in self?.viewModel.allowSwitching() })
        }

        menu.addItem(.separator())
        menu.addItem(LineMenuItem(String(localized: "Settings…"), key: ",") { [weak self] in self?.openSettings() })
        menu.addItem(LineMenuItem(String(localized: "Quit iDesk"), key: "q") { NSApp.terminate(nil) })
    }

    private func fillDesktopActions(_ menu: NSMenu) {
        let previous = LineMenuItem(String(localized: "Previous Desktop")) { [weak self] in self?.viewModel.previousDesktop() }
        previous.showShortcut(viewModel.previousShortcut)
        menu.addItem(previous)
        let rename = LineMenuItem(String(localized: "Rename Current Desktop…")) { [weak self] in self?.viewModel.renameCurrent() }
        rename.showShortcut(viewModel.renameShortcut)
        menu.addItem(rename)
        let toggle = LineMenuItem(String(localized: "Show or Hide the Line")) { [weak self] in self?.viewModel.toggleLine() }
        toggle.showShortcut(viewModel.toggleShortcut)
        menu.addItem(toggle)

        menu.addItem(.separator())
        let moveGroup = viewModel.moveWindowGroup
        if !moveGroup.choices.isEmpty { menu.addItem(submenu(for: moveGroup)) }
        let undo = LineMenuItem(String(localized: "Undo Window Move")) { [weak self] in self?.viewModel.undoMove() }
        undo.isEnabled = viewModel.canUndoMove
        undo.showShortcut(viewModel.undoShortcut)
        menu.addItem(undo)

        menu.addItem(.separator())
        menu.addItem(LineMenuItem(String(localized: "Add Desktop")) { [weak self] in self?.viewModel.addDesktop() })
        let deletable = viewModel.deletableDesktops
        let deleteItem = groupItem(String(localized: "Delete Desktop"), menu: LazyMenu { [weak self] menu in
            for entry in deletable {
                let space = entry.space
                menu.addItem(LineMenuItem(entry.title + "…") { self?.viewModel.delete(space) })
            }
        })
        deleteItem.isEnabled = !deletable.isEmpty
        menu.addItem(deleteItem)
    }

    private func fillPresets(_ menu: NSMenu) {
        for preset in viewModel.presets.suggestions + viewModel.presets.presets {
            menu.addItem(LineMenuItem(preset.name) { [weak self] in self?.viewModel.applyPreset(preset) })
        }
    }

    private func groupItem(_ title: String, menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Which screens are on, then how bright and warm each one is.
    private func fillScreens(_ menu: NSMenu) {
        if let groups = viewModel.screenGroups {
            addChoices(of: groups.arrangements, to: menu)
            if !groups.screens.choices.isEmpty {
                menu.addItem(.separator())
                menu.addItem(header(groups.screens.title))
                addChoices(of: groups.screens, to: menu)
            }
            if groups.canTurnAllOn {
                menu.addItem(.separator())
                let restore = LineMenuItem(String(localized: "Turn Every Screen Back On")) { [weak self] in self?.viewModel.turnAllScreensOn() }
                restore.showShortcut(viewModel.restoreDisplaysShortcut)
                menu.addItem(restore)
            }
        }
        if let tuning = viewModel.tuning { addTuning(tuning, to: menu) }
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// A brightness and a warmth slider for each external screen, and the
    /// Night Shift switch.
    private func addTuning(_ tuning: ScreenTuningViewModel, to menu: NSMenu) {
        sliders = [:]
        presetItems = [:]
        for screen in tuning.screens {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(header(screen.name))
            let brightness = sliderRow(
                "brightness \(screen.id) \(screen.brightnessRange)", title: String(localized: "Brightness"),
                low: "sun.min", high: "sun.max", value: screen.brightness, range: screen.brightnessRange
            ) { [weak tuning] in tuning?.setBrightness($0, for: screen.id) }
            sliders[screen.id] = brightness
            menu.addItem(item(showing: brightness))
            menu.addItem(item(showing: sliderRow(
                "warmth \(screen.id)", title: String(localized: "Warmth"),
                low: "snowflake", high: "flame", value: screen.warmth, range: 0...1
            ) { [weak tuning] in tuning?.setWarmth($0, for: screen.id) }))
            if !screen.colorPresets.isEmpty { menu.addItem(colorModeMenu(for: screen, tuning: tuning)) }
        }
        if tuning.hasNightShift {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let night = LineMenuItem(String(localized: "Night Shift (All Screens)")) { [weak tuning] in
                tuning?.setNightShift(!(tuning?.nightShift?.isOn ?? false))
            }
            night.state = tuning.nightShift?.isOn == true ? .on : .off
            night.showShortcut(viewModel.nightShiftShortcut)
            nightShiftItem = night
            night.image = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: nil)
            menu.addItem(night)
        }
    }

    private func sliderRow(_ key: String, title: String, low: String, high: String, value: Double, range: ClosedRange<Double>,
                           onChange: @escaping (Double) -> Void) -> MenuSliderView {
        let row = sliderRows[key] ?? MenuSliderView(title: title, low: low, high: high, value: value, range: range, onChange: onChange)
        sliderRows[key] = row
        row.show(value)
        return row
    }

    private func item(showing view: NSView) -> NSMenuItem {
        // A view can only be in one item, and the last menu's may still have it.
        view.enclosingMenuItem?.view = nil
        let item = NSMenuItem()
        item.view = view
        return item
    }

    /// The color modes a screen offers, with its current one ticked.
    private func colorModeMenu(for screen: ScreenTuningViewModel.Screen, tuning: ScreenTuningViewModel) -> NSMenuItem {
        let modes = NSMenu()
        modes.autoenablesItems = false
        var items: [Int: NSMenuItem] = [:]
        for preset in screen.colorPresets {
            let item = LineMenuItem(preset.name) { [weak tuning] in tuning?.setColorPreset(preset.value, for: screen.id) }
            item.state = preset.value == screen.colorPreset ? .on : .off
            items[preset.value] = item
            modes.addItem(item)
        }
        presetItems[screen.id] = items
        return groupItem(String(localized: "Color Mode"), menu: modes)
    }

    /// A submenu of mutually exclusive options with the current one ticked.
    private func submenu(for group: MenuBarViewModel.ChoiceGroup) -> NSMenuItem {
        groupItem(group.title, menu: LazyMenu { [weak self] in self?.addChoices(of: group, to: $0) })
    }

    private func addChoices(of group: MenuBarViewModel.ChoiceGroup, to menu: NSMenu) {
        for choice in group.choices {
            let item = LineMenuItem(choice.title, handler: choice.select)
            item.state = choice.isSelected ? .on : .off
            item.isEnabled = choice.isEnabled
            if let symbol = choice.symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(item)
        }
    }
}

/// A submenu that stays empty until it opens. Most submenus are only passed
/// over on the way to another row, and building all of them made the menu
/// slow to open and to follow the pointer.
final class LazyMenu: NSMenu, NSMenuDelegate {
    private let fill: (NSMenu) -> Void
    var onVisibilityChange: ((Bool) -> Void)?

    init(fill: @escaping (NSMenu) -> Void) {
        self.fill = fill
        super.init(title: "")
        autoenablesItems = false
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        removeAllItems()
        fill(self)
    }

    func menuWillOpen(_ menu: NSMenu) { onVisibilityChange?(true) }
    func menuDidClose(_ menu: NSMenu) { onVisibilityChange?(false) }

    /// The shortcuts shown are hints for system-wide ones, so a key press
    /// does not have to fill every submenu to look for its item.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }
}

/// A menu row with a title and a slider between two symbols. The slider
/// reports every change while it is dragged.
final class MenuSliderView: NSView {
    private let slider: NSSlider
    private let onChange: (Double) -> Void

    init(title: String, low: String, high: String, value: Double, range: ClosedRange<Double>,
         onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        slider.target = self
        slider.action = #selector(changed)
        slider.isContinuous = true
        slider.setAccessibilityLabel(title)

        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        // Placed by hand: a menu asks its views for their size several times
        // while it opens, and Auto Layout would solve the row each time.
        label.frame = NSRect(x: 14, y: 25, width: 212, height: 15)
        label.autoresizingMask = .width
        let lowIcon = Self.icon(low, x: 14)
        let highIcon = Self.icon(high, x: 208)
        highIcon.autoresizingMask = .minXMargin
        slider.frame = NSRect(x: 38, y: 3, width: 164, height: 20)
        slider.autoresizingMask = .width
        autoresizingMask = .width
        for view in [label, lowIcon, slider, highIcon] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func icon(_ symbol: String, x: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        view.contentTintColor = .secondaryLabelColor
        view.frame = NSRect(x: x, y: 4, width: 18, height: 18)
        return view
    }

    @objc private func changed() { onChange(slider.doubleValue) }

    /// Moves the slider to what the screen now says, unless a drag is under way.
    func show(_ value: Double) {
        guard NSEvent.pressedMouseButtons & 1 == 0, abs(slider.doubleValue - value) > 0.001 else { return }
        slider.doubleValue = value
    }
}

extension NSMenuItem {
    /// Shows a shortcut written like "⌃⌥D" next to the item. It is only a
    /// hint: the shortcut itself is registered system-wide.
    func showShortcut(_ shortcut: String) {
        var modifiers: NSEvent.ModifierFlags = []
        if shortcut.contains("⌘") { modifiers.insert(.command) }
        if shortcut.contains("⌃") { modifiers.insert(.control) }
        if shortcut.contains("⌥") { modifiers.insert(.option) }
        if shortcut.contains("⇧") { modifiers.insert(.shift) }
        let key = shortcut.filter { !"⌘⌃⌥⇧".contains($0) }.lowercased()
        // Arrows, Tab and Return are special keys in a menu; the hint is
        // only for plain characters.
        guard !modifiers.isEmpty, key.count == 1, key.unicodeScalars.allSatisfy(\.isASCII) else { return }
        keyEquivalent = key
        keyEquivalentModifierMask = modifiers
    }
}
