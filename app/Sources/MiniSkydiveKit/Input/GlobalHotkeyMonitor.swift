import AppKit
import Carbon.HIToolbox
import Foundation

/// Clean-room global Carbon shortcut manager (customizable shortcuts, defaulting to `⌃Space`, `⌥Space`, `⌥D`)
/// plus physical `Esc` / `Esc×2` safety stop detector.
public final class GlobalHotkeyMonitor {
    public var onToggleVoiceMute: (() -> Void)?
    public var onToggleFloatingBar: (() -> Void)?
    public var onToggleDrawMode: (() -> Void)?
    public var onEscapePressed: ((Bool) -> Void)? // isDoubleEscape

    public private(set) var toggleVoiceShortcut: ShortcutBinding = .defaultToggleVoice
    public private(set) var toggleBarShortcut: ShortcutBinding = .defaultToggleBar
    public private(set) var toggleDrawShortcut: ShortcutBinding = .defaultToggleDraw

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var keyMonitors: [Any] = []
    private var lastEscapeTime: TimeInterval = 0
    private var isStarted: Bool = false
    private var isPausedForRecording: Bool = false

    private static let signature: OSType = 0x4D53_4B59 // 'MSKY'
    private enum HotkeyID: UInt32 {
        case toggleVoice = 1
        case toggleBar = 2
        case toggleDraw = 3
    }

    public init() {}

    deinit {
        stop()
    }

    public func start() {
        isStarted = true
        registerCarbonHotkeys()
        installEscapeMonitors()
    }

    public func stop() {
        isStarted = false
        unregisterCarbonHotkeys()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        for mon in keyMonitors {
            NSEvent.removeMonitor(mon)
        }
        keyMonitors.removeAll()
    }

    public func updateShortcuts(
        voice: ShortcutBinding,
        bar: ShortcutBinding,
        draw: ShortcutBinding
    ) {
        toggleVoiceShortcut = voice
        toggleBarShortcut = bar
        toggleDrawShortcut = draw
        guard isStarted, !isPausedForRecording else { return }
        unregisterCarbonHotkeys()
        registerConfiguredHotkeys()
    }

    public func setPausedForRecording(_ paused: Bool) {
        guard isPausedForRecording != paused else { return }
        isPausedForRecording = paused
        guard isStarted else { return }
        if paused {
            unregisterCarbonHotkeys()
        } else {
            registerConfiguredHotkeys()
        }
    }

    private func unregisterCarbonHotkeys() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    private func registerCarbonHotkeys() {
        if eventHandlerRef == nil {
            var eventSpec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, event, userData -> OSStatus in
                    guard let userData, let event else { return noErr }
                    let monitor = Unmanaged<GlobalHotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
                    var hotKeyID = EventHotKeyID()
                    let err = GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hotKeyID
                    )
                    guard err == noErr else { return noErr }
                    DispatchQueue.main.async {
                        switch HotkeyID(rawValue: hotKeyID.id) {
                        case .toggleVoice: monitor.onToggleVoiceMute?()
                        case .toggleBar: monitor.onToggleFloatingBar?()
                        case .toggleDraw: monitor.onToggleDrawMode?()
                        case .none: break
                        }
                    }
                    return noErr
                },
                1,
                &eventSpec,
                selfPtr,
                &eventHandlerRef
            )
            guard status == noErr else { return }
        }
        unregisterCarbonHotkeys()
        if !isPausedForRecording {
            registerConfiguredHotkeys()
        }
    }

    private func registerConfiguredHotkeys() {
        registerOne(id: .toggleVoice, keyCode: toggleVoiceShortcut.keyCode, modifiers: toggleVoiceShortcut.carbonModifiers)
        registerOne(id: .toggleBar, keyCode: toggleBarShortcut.keyCode, modifiers: toggleBarShortcut.carbonModifiers)
        registerOne(id: .toggleDraw, keyCode: toggleDrawShortcut.keyCode, modifiers: toggleDrawShortcut.carbonModifiers)
    }

    private func registerOne(id: HotkeyID, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.signature, id: id.rawValue)
        if RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr,
           let ref {
            hotKeyRefs.append(ref)
        }
    }

    private func installEscapeMonitors() {
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] ev in
            self?.handleKeyDown(ev)
        }) {
            keyMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] ev in
            self?.handleKeyDown(ev)
            return ev
        }) {
            keyMonitors.append(local)
        }
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard !isPausedForRecording else { return }
        guard event.keyCode == MiniSkydiveConstants.escapeKeyCode, !event.isARepeat else { return }
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == MiniSkydiveConstants.syntheticEventTag {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = (now - lastEscapeTime) <= 0.45
        lastEscapeTime = isDouble ? 0 : now
        DispatchQueue.main.async { [weak self] in
            self?.onEscapePressed?(isDouble)
        }
    }
}
