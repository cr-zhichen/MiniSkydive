import AppKit
import Combine
import MiniSkydiveKit
import SwiftUI

/// Borderless, draggable, non-activating floating NSPanel hosting the MiniSkydive Companion Bar.
final class FloatingBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        sharingType = .readOnly
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
}

@MainActor
final class MiniSkydiveAppDelegate: NSObject, NSApplicationDelegate {
    private let vm = MiniSkydiveViewModel()
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var toggleBarMenuItem: NSMenuItem?
    private var toggleLiveMenuItem: NSMenuItem?
    private var toggleDrawMenuItem: NSMenuItem?
    private var floatingPanel: FloatingBarPanel?
    private var mountedIndicatorStyle: FloatingIndicatorStyle?
    private var currentBarHeight: CGFloat = 86
    private var currentOrbSize: CGSize = CGSize(width: 56, height: 56)
    private var settingsWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var editKeyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()
        installEditShortcutMonitor()
        setupMenuBar()
        setupFloatingPanel()
        wireSyntheticPointerPassThrough()

        vm.overlay.floatingBarWindow = floatingPanel
        vm.onToggleBarRequested = { [weak self] in
            self?.toggleFloatingPanel(focus: true)
        }

        // Keep the Floating Indicator clickable above the full-screen Metal ink canvas during Draw mode (⌥D)
        vm.overlay.model.$drawModeActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] drawing in
                self?.floatingPanel?.level = drawing
                    ? NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
                    : .floating
            }
            .store(in: &cancellables)

        // Rebuild / reposition floating panel immediately when switching between top orb and bottom bar
        vm.$indicatorStyle
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncFloatingPanelContentAndPosition(reposition: true)
            }
            .store(in: &cancellables)

        // Follow whichever display the model is operating / clicking on across multi-monitor setups
        vm.$activeTargetDisplayId
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] displayId in
                self?.positionFloatingPanel(onDisplayId: displayId)
            }
            .store(in: &cancellables)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.positionFloatingPanel(onDisplayId: self.vm.activeTargetDisplayId)
            }
        }

        // Reflect active/idle state on menu bar accessibility label
        vm.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                self?.statusItem?.button?.setAccessibilityLabel(
                    phase == .idle ? "MiniSkydive" : "MiniSkydive, \(phase.displayTitle)"
                )
            }
            .store(in: &cancellables)

        vm.startApp()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showFloatingPanel(focus: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = editKeyMonitor {
            NSEvent.removeMonitor(monitor)
            editKeyMonitor = nil
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        vm.shutdown()
    }

    /// Standard application & Edit menu so Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z work in all windows.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "Settings…"), action: #selector(menuOpenSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit MiniSkydive"), action: #selector(menuQuit), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    /// Route Cmd+V/C/X/A/Z directly to the focused text field even inside a `.nonactivatingPanel`
    /// (where `NSApp.isActive` is false and menu-bar key equivalents would otherwise be ignored).
    private func installEditShortcutMonitor() {
        editKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else {
                return event
            }
            guard let key = event.charactersIgnoringModifiers?.lowercased() else {
                return event
            }
            if flags == [.command, .shift], key == "z" {
                if NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) { return nil }
                return event
            }
            guard flags == [.command] else { return event }
            let action: Selector?
            switch key {
            case "v": action = #selector(NSText.paste(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "x": action = #selector(NSText.cut(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            default: action = nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: nil) {
                return nil
            }
            return event
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            if let img = loadBrandMenuIcon() {
                btn.image = img
            } else {
                btn.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "MiniSkydive")
            }
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
            btn.setAccessibilityLabel("MiniSkydive")
        }

        let menu = NSMenu()
        let toggleBar = NSMenuItem(title: "", action: #selector(menuToggleBar), keyEquivalent: "")
        toggleBar.target = self
        menu.addItem(toggleBar)
        self.toggleBarMenuItem = toggleBar

        let toggleLive = NSMenuItem(title: "", action: #selector(menuToggleLive), keyEquivalent: "")
        toggleLive.target = self
        menu.addItem(toggleLive)
        self.toggleLiveMenuItem = toggleLive

        let toggleDraw = NSMenuItem(title: "", action: #selector(menuToggleDraw), keyEquivalent: "")
        toggleDraw.target = self
        menu.addItem(toggleDraw)
        self.toggleDrawMenuItem = toggleDraw

        refreshShortcutMenuTitles()
        Publishers.CombineLatest3(vm.$toggleVoiceShortcut, vm.$toggleBarShortcut, vm.$toggleDrawShortcut)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in
                self?.refreshShortcutMenuTitles()
            }
            .store(in: &cancellables)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: String(localized: "Settings & API…"), action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let historyItem = NSMenuItem(title: String(localized: "Task History…"), action: #selector(menuOpenHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit MiniSkydive"), action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        self.statusMenu = menu
        self.statusItem = item
    }

    private func refreshShortcutMenuTitles() {
        toggleBarMenuItem?.title = String(localized: "Show / Hide Floating Bar (\(vm.toggleBarShortcut.displayString))")
        toggleLiveMenuItem?.title = String(localized: "Toggle Live Voice (\(vm.toggleVoiceShortcut.displayString))")
        toggleDrawMenuItem?.title = String(localized: "Draw on Screen (\(vm.toggleDrawShortcut.displayString))")
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = (event?.type == .rightMouseUp) || (event?.modifierFlags.contains(.control) == true)
        if isRightClick, let menu = statusMenu, let item = statusItem {
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            toggleFloatingPanel(focus: true)
        }
    }

    private func loadBrandMenuIcon() -> NSImage? {
        if let url = Bundle.main.url(forResource: "BrandMark", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 18, height: 18)
            return img
        }
        return nil
    }

    private func setupFloatingPanel() {
        let screen = OverlayController.screen(forDisplayID: vm.activeTargetDisplayId) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = OverlayController.floatingPanelRect(
            style: vm.indicatorStyle,
            visibleFrame: visible,
            barHeight: currentBarHeight,
            orbSize: currentOrbSize
        )
        let panel = FloatingBarPanel(contentRect: rect)
        self.floatingPanel = panel
        syncFloatingPanelContentAndPosition(reposition: true)
        panel.orderFrontRegardless()
    }

    /// Allow MiniSkydive's own synthetic pointer actions to pass straight through its floating indicator
    /// while keeping all physical user clicks hitting the indicator normally.
    private func wireSyntheticPointerPassThrough() {
        vm.session.executor.syntheticPassThroughRectProvider = { [weak self] in
            let fetch: () -> CGRect? = {
                guard let panel = self?.floatingPanel, panel.isVisible else { return nil }
                let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
                return OverlayController.quartzGlobalRect(
                    forAppKitFrame: panel.frame,
                    primaryScreenHeight: primaryHeight
                )
            }
            if Thread.isMainThread {
                return fetch()
            }
            return DispatchQueue.main.sync(execute: fetch)
        }

        vm.session.executor.onSyntheticPointerPassThrough = { [weak self] passThrough in
            let apply = {
                self?.floatingPanel?.ignoresMouseEvents = passThrough
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.sync(execute: apply)
            }
        }
    }

    private func syncFloatingPanelContentAndPosition(reposition: Bool) {
        guard let panel = floatingPanel else { return }
        let style = vm.indicatorStyle
        if mountedIndicatorStyle != style {
            mountedIndicatorStyle = style
            panel.isMovableByWindowBackground = (style == .bar)
            let rootView: AnyView
            switch style {
            case .orb:
                currentOrbSize = CGSize(width: 56, height: 56)
                rootView = AnyView(
                    TopOrbIndicatorView(
                        vm: vm,
                        onToggleVoice: { [weak self] in
                            self?.toggleVoiceFromOrb()
                        },
                        onShowContextMenu: { [weak self] view, event in
                            self?.showOrbContextMenu(in: view, event: event)
                        },
                        onSizeChange: { [weak self] newSize in
                            self?.resizeOrbPanel(to: newSize)
                        }
                    )
                    .environment(\.locale, vm.resolvedLocale)
                )
            case .bar:
                rootView = AnyView(
                    FloatingCompanionView(
                        vm: vm,
                        openSettings: { [weak self] in self?.openSettingsWindow() },
                        openHistory: { [weak self] in self?.openHistoryWindow() },
                        onHeightChange: { [weak self] newHeight in
                            self?.resizeFloatingPanel(toHeight: newHeight)
                        }
                    )
                    .environment(\.locale, vm.resolvedLocale)
                )
            }
            let hostView = NSHostingView(rootView: rootView)
            hostView.autoresizingMask = [.width, .height]
            hostView.wantsLayer = true
            hostView.layer?.backgroundColor = NSColor.clear.cgColor
            panel.contentView = hostView
        }
        if reposition {
            positionFloatingPanel(onDisplayId: vm.activeTargetDisplayId)
        }
    }

    private func positionFloatingPanel(onDisplayId displayId: CGDirectDisplayID) {
        guard let panel = floatingPanel else { return }
        let screen = OverlayController.screen(forDisplayID: displayId) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = OverlayController.floatingPanelRect(
            style: vm.indicatorStyle,
            visibleFrame: visible,
            barHeight: currentBarHeight,
            orbSize: currentOrbSize
        )
        if panel.frame != rect {
            panel.setFrame(rect, display: true, animate: false)
            panel.contentView?.frame = NSRect(origin: .zero, size: rect.size)
        }
    }

    private func resizeOrbPanel(to targetSize: CGSize) {
        guard vm.indicatorStyle == .orb, let panel = floatingPanel else { return }
        let clamped = CGSize(
            width: max(56, min(420, ceil(targetSize.width))),
            height: max(56, min(280, ceil(targetSize.height)))
        )
        guard abs(currentOrbSize.width - clamped.width) > 1 || abs(currentOrbSize.height - clamped.height) > 1 else {
            return
        }
        currentOrbSize = clamped
        let screen = OverlayController.screen(forDisplayID: vm.activeTargetDisplayId) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = OverlayController.floatingPanelRect(
            style: .orb,
            visibleFrame: visible,
            barHeight: currentBarHeight,
            orbSize: clamped
        )
        panel.setFrame(rect, display: true, animate: false)
        panel.contentView?.frame = NSRect(origin: .zero, size: rect.size)
    }

    private func resizeFloatingPanel(toHeight targetHeight: CGFloat) {
        guard vm.indicatorStyle == .bar, let panel = floatingPanel else { return }
        let clamped = max(82, min(680, ceil(targetHeight)))
        currentBarHeight = clamped
        var frame = panel.frame
        let widthChanged = abs(frame.size.width - 596) > 1
        guard widthChanged || abs(frame.size.height - clamped) > 1 else { return }
        // Keep bottom edge anchored so drawers & reply cards grow upward
        frame.size.width = 596
        frame.size.height = clamped
        panel.setFrame(frame, display: true, animate: false)
    }

    private func toggleVoiceFromOrb() {
        if vm.liveEnabled {
            vm.stopCurrentTask()
            vm.setLive(false)
        } else {
            vm.setLive(true)
        }
    }

    private func showOrbContextMenu(in view: NSView, event: NSEvent) {
        let menu = NSMenu()

        let statusTitle: String = {
            if vm.connection != .connected {
                return String(localized: "Status: Offline")
            }
            if vm.activeTask != nil || vm.phase == .working {
                return String(localized: "Status: Working")
            }
            return vm.liveEnabled ? String(localized: "Status: Listening") : String(localized: "Status: Paused")
        }()
        let statusItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        let voiceTitle = vm.liveEnabled
            ? String(localized: "Pause Voice (\(vm.toggleVoiceShortcut.displayString))")
            : String(localized: "Start Voice (\(vm.toggleVoiceShortcut.displayString))")
        let voiceItem = NSMenuItem(title: voiceTitle, action: #selector(menuToggleLive), keyEquivalent: "")
        voiceItem.target = self
        menu.addItem(voiceItem)

        if vm.activeTask != nil || vm.phase == .working {
            let stopItem = NSMenuItem(title: String(localized: "Stop Current Task"), action: #selector(menuStopCurrentTask), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
        }

        if vm.connection != .connected {
            let reconnectItem = NSMenuItem(title: String(localized: "Reconnect"), action: #selector(menuReconnect), keyEquivalent: "")
            reconnectItem.target = self
            menu.addItem(reconnectItem)
        }

        menu.addItem(.separator())

        let driveItem = NSMenuItem(title: String(localized: "Allow desktop control (Drive mode)"), action: #selector(menuToggleDriveMode), keyEquivalent: "")
        driveItem.target = self
        driveItem.state = vm.driveMode ? .on : .off
        menu.addItem(driveItem)

        let nonIntrusiveItem = NSMenuItem(title: String(localized: "Non-intrusive cursor mode (avoid stealing mouse)"), action: #selector(menuToggleNonIntrusiveCursor), keyEquivalent: "")
        nonIntrusiveItem.target = self
        nonIntrusiveItem.state = vm.nonIntrusiveCursorMode ? .on : .off
        menu.addItem(nonIntrusiveItem)

        let drawItem = NSMenuItem(title: String(localized: "Draw on Screen (\(vm.toggleDrawShortcut.displayString))"), action: #selector(menuToggleDraw), keyEquivalent: "")
        drawItem.target = self
        drawItem.state = vm.overlay.model.drawModeActive ? .on : .off
        menu.addItem(drawItem)

        if vm.overlay.hasVisibleOverlay {
            let clearInkItem = NSMenuItem(title: String(localized: "Clear Ink"), action: #selector(menuClearInk), keyEquivalent: "")
            clearInkItem.target = self
            menu.addItem(clearInkItem)
        }

        menu.addItem(.separator())

        let switchStyleItem = NSMenuItem(title: String(localized: "Switch to Bottom Companion Bar"), action: #selector(menuSwitchToClassicBar), keyEquivalent: "")
        switchStyleItem.target = self
        menu.addItem(switchStyleItem)

        let historyItem = NSMenuItem(title: String(localized: "Task History…"), action: #selector(menuOpenHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)

        let settingsItem = NSMenuItem(title: String(localized: "Settings & API…"), action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit MiniSkydive"), action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    func showFloatingPanel(focus: Bool = false) {
        guard let panel = floatingPanel else { return }
        panel.orderFrontRegardless()
        if focus && vm.indicatorStyle == .bar {
            panel.makeKey()
        }
    }

    func toggleFloatingPanel(focus: Bool = false) {
        guard let panel = floatingPanel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showFloatingPanel(focus: focus)
        }
    }

    func openSettingsWindow() {
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 680, height: 500)
        win.title = String(localized: "MiniSkydive Settings")
        win.isReleasedWhenClosed = false
        win.center()
        win.contentView = NSHostingView(
            rootView: SettingsWindowView(vm: vm)
                .environment(\.locale, vm.resolvedLocale)
        )
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }

    func openHistoryWindow() {
        if let win = historyWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = String(localized: "MiniSkydive Task History")
        win.isReleasedWhenClosed = false
        win.center()
        win.contentView = NSHostingView(
            rootView: HistoryWindowView(vm: vm)
                .environment(\.locale, vm.resolvedLocale)
        )
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.historyWindow = win
    }

    @objc private func menuToggleBar() { toggleFloatingPanel(focus: true) }
    @objc private func menuToggleLive() { toggleVoiceFromOrb() }
    @objc private func menuStopCurrentTask() { vm.stopCurrentTask() }
    @objc private func menuReconnect() { vm.bootAndConnect() }
    @objc private func menuToggleDriveMode() { vm.driveMode.toggle() }
    @objc private func menuToggleNonIntrusiveCursor() { vm.nonIntrusiveCursorMode.toggle() }
    @objc private func menuToggleDraw() { vm.overlay.toggleDrawMode() }
    @objc private func menuClearInk() { vm.overlay.clearInk() }
    @objc private func menuSwitchToClassicBar() { vm.indicatorStyle = .bar }
    @objc private func menuOpenSettings() { openSettingsWindow() }
    @objc private func menuOpenHistory() { openHistoryWindow() }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}

@main
struct MiniSkydiveEntrypoint {
    static func main() {
        let app = NSApplication.shared
        let delegate = MiniSkydiveAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
