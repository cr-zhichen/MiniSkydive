import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Parsed representation of a wire GUI action sent over `/v1/session`.
public enum WireGUIAction: Equatable, Sendable {
    case move(x: Double, y: Double)
    case click(x: Double, y: Double, button: String, clicks: Int)
    case drag(x1: Double, y1: Double, x2: Double, y2: Double)
    case scroll(x: Double, y: Double, dx: Int32, dy: Int32)
    case typeText(String)
    case press(keys: [String])
    case wait(milliseconds: Int)
    case done(String)
}

/// Clean-room native macOS Quartz (CGEvent) + Accessibility (AXUIElement) executor
/// with Retina display coordinate mapping and optional hybrid non-intrusive cursor mode.
public final class QuartzActionExecutor: @unchecked Sendable {
    private static let axPressableRoles: Set<String> = [
        kAXButtonRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXMenuItemRole as String,
        kAXMenuBarItemRole as String,
        kAXPopUpButtonRole as String,
        kAXMenuButtonRole as String,
        kAXDisclosureTriangleRole as String,
        kAXIncrementorRole as String,
        "AXLink",
        "AXTab",
        "AXToolbarButton",
        "AXDockItem",
        "AXSegmentedControl",
    ]

    private let stateLock = NSLock()
    private var _nonIntrusiveCursorMode: Bool = true
    private var _onSyntheticPointerPassThrough: ((Bool) -> Void)?
    private var _syntheticPassThroughRectProvider: (() -> CGRect?)?
    private var lastPhysicalMouseAt: CFAbsoluteTime = 0
    private var physicalButtonDownAt: CFAbsoluteTime = 0
    private var isPhysicalButtonDown: Bool = false
    private var mouseMonitors: [Any] = []

    public var nonIntrusiveCursorMode: Bool {
        get { stateLock.withLock { _nonIntrusiveCursorMode } }
        set { stateLock.withLock { _nonIntrusiveCursorMode = newValue } }
    }

    /// Optional hook to temporarily make MiniSkydive's own floating indicator click-through
    /// during synthetic pointer actions, while keeping physical user clicks hitting the indicator.
    public var onSyntheticPointerPassThrough: ((Bool) -> Void)? {
        get { stateLock.withLock { _onSyntheticPointerPassThrough } }
        set { stateLock.withLock { _onSyntheticPointerPassThrough = newValue } }
    }

    /// Optional provider returning MiniSkydive's floating panel rect in Quartz global top-left coordinates.
    /// When set, click-through is enabled only when a synthetic pointer target overlaps the panel.
    public var syntheticPassThroughRectProvider: (() -> CGRect?)? {
        get { stateLock.withLock { _syntheticPassThroughRectProvider } }
        set { stateLock.withLock { _syntheticPassThroughRectProvider = newValue } }
    }

    public static func shouldEnablePassThrough(
        for points: [CGPoint],
        panelQuartzRect: CGRect?,
        margin: CGFloat = 10
    ) -> Bool {
        guard let rect = panelQuartzRect, !rect.isEmpty, !points.isEmpty else { return false }
        let expanded = rect.insetBy(dx: -margin, dy: -margin)
        return points.contains { expanded.contains($0) }
    }

    private func withSyntheticPassThrough<T>(points: [CGPoint], body: () -> T) -> T {
        let (toggle, rectProvider) = stateLock.withLock {
            (_onSyntheticPointerPassThrough, _syntheticPassThroughRectProvider)
        }
        guard let toggle else { return body() }
        let needsToggle: Bool
        if let rectProvider {
            needsToggle = Self.shouldEnablePassThrough(for: points, panelQuartzRect: rectProvider())
        } else {
            needsToggle = true
        }
        guard needsToggle else { return body() }
        toggle(true)
        usleep(4_000)
        defer { toggle(false) }
        return body()
    }

    private static let axInteractiveRoles: Set<String> = axPressableRoles.union([
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        "AXSearchField",
        kAXComboBoxRole as String,
    ])

    public struct AXSnapCandidate: Equatable, Sendable {
        public let rect: CGRect
        public let role: String

        public init(rect: CGRect, role: String) {
            self.rect = rect
            self.role = role
        }
    }

    /// Pick the nearest reasonable interactive AX control center within `maxDistance` points
    /// when a click lands on empty/non-interactive space next to a button, link, or input.
    public static func selectSnapTarget(
        origin: CGPoint,
        candidates: [AXSnapCandidate],
        maxDistance: CGFloat = 28
    ) -> CGPoint? {
        var bestPoint: CGPoint?
        var bestDist = maxDistance + 0.001
        for c in candidates {
            guard axInteractiveRoles.contains(c.role),
                  c.rect.width >= 8, c.rect.height >= 8,
                  c.rect.width <= 320, c.rect.height <= 120 else {
                continue
            }
            let center = CGPoint(x: c.rect.midX, y: c.rect.midY)
            let d = hypot(center.x - origin.x, center.y - origin.y)
            if d < bestDist {
                bestDist = d
                bestPoint = center
            }
        }
        return bestPoint
    }

    private func axElementInfo(at point: CGPoint) -> (element: AXUIElement, role: String, rect: CGRect)? {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              var current = hitRef else {
            return nil
        }
        let selfPID = getpid()
        for _ in 0..<4 {
            var pid: pid_t = 0
            if AXUIElementGetPid(current, &pid) == .success, pid == selfPID {
                return nil
            }
            var roleVal: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &roleVal) == .success)
                ? (roleVal as? String)
                : nil
            if let role, Self.axInteractiveRoles.contains(role) {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, kAXPositionAttribute as CFString, &posRef) == .success,
                   AXUIElementCopyAttributeValue(current, kAXSizeAttribute as CFString, &sizeRef) == .success,
                   let posVal = posRef, let sizeVal = sizeRef,
                   CFGetTypeID(posVal) == AXValueGetTypeID(),
                   CFGetTypeID(sizeVal) == AXValueGetTypeID() {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
                       AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) {
                        return (current, role, CGRect(origin: pt, size: sz))
                    }
                }
            }
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parent = parentVal,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                break
            }
            current = parent as! AXUIElement
        }
        return nil
    }

    /// If `point` lands on non-interactive empty space, probe a tight ring (12pt & 22pt) for a nearby
    /// interactive AX control and snap to its center to absorb small vision-model grounding drift.
    private func snapPointToNearbyAXControl(_ point: CGPoint) -> CGPoint {
        if axElementInfo(at: point) != nil {
            return point
        }
        let offsets: [(CGFloat, CGFloat)] = [
            (0, -12), (0, 12), (-12, 0), (12, 0),
            (0, -22), (0, 22), (-22, 0), (22, 0),
            (-16, -16), (16, -16), (-16, 16), (16, 16),
        ]
        var candidates: [AXSnapCandidate] = []
        for (dx, dy) in offsets {
            let probe = CGPoint(x: point.x + dx, y: point.y + dy)
            if let hit = axElementInfo(at: probe) {
                candidates.append(AXSnapCandidate(rect: hit.rect, role: hit.role))
            }
        }
        return Self.selectSnapTarget(origin: point, candidates: candidates, maxDistance: 28) ?? point
    }

    public static func isReliableAXPressRole(_ role: String?) -> Bool {
        guard let role else { return false }
        return axPressableRoles.contains(role)
    }

    public static func shouldYieldForPhysicalMouse(
        now: CFAbsoluteTime,
        lastPhysicalMoveAt: CFAbsoluteTime,
        isButtonDown: Bool,
        buttonDownAt: CFAbsoluteTime,
        settleSeconds: CFAbsoluteTime = 0.22
    ) -> Bool {
        if isButtonDown && (now - buttonDownAt) < 3.0 {
            return true
        }
        return lastPhysicalMoveAt > 0 && (now - lastPhysicalMoveAt) < settleSeconds
    }
    private static let keycodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "home": 115, "pageup": 116, "page_up": 116, "forwarddelete": 117, "del": 117,
        "end": 119, "pagedown": 121, "page_down": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    public init() {}

    deinit {
        stopMonitoringPhysicalMouse()
    }

    public func startMonitoringPhysicalMouse() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let alreadyInstalled = !self.mouseMonitors.isEmpty
            self.stateLock.unlock()
            guard !alreadyInstalled else { return }

            let moveMask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
            let btnMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]
            var installed: [Any] = []
            if let m1 = NSEvent.addGlobalMonitorForEvents(matching: moveMask, handler: { [weak self] ev in
                self?.recordPhysicalMouseEvent(ev)
            }) {
                installed.append(m1)
            }
            if let m2 = NSEvent.addGlobalMonitorForEvents(matching: btnMask, handler: { [weak self] ev in
                self?.recordPhysicalMouseEvent(ev)
            }) {
                installed.append(m2)
            }
            self.stateLock.withLock {
                self.mouseMonitors = installed
            }
        }
    }

    public func stopMonitoringPhysicalMouse() {
        let monitors: [Any] = stateLock.withLock {
            let old = mouseMonitors
            mouseMonitors.removeAll()
            isPhysicalButtonDown = false
            return old
        }
        guard !monitors.isEmpty else { return }
        if Thread.isMainThread {
            for mon in monitors { NSEvent.removeMonitor(mon) }
        } else {
            DispatchQueue.main.async {
                for mon in monitors { NSEvent.removeMonitor(mon) }
            }
        }
    }

    private func recordPhysicalMouseEvent(_ event: NSEvent) {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == MiniSkydiveConstants.syntheticEventTag {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        stateLock.withLock {
            lastPhysicalMouseAt = now
            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                isPhysicalButtonDown = true
                physicalButtonDownAt = now
            case .leftMouseUp, .rightMouseUp:
                isPhysicalButtonDown = false
            default:
                break
            }
        }
    }

    private func waitForPhysicalMouseIdle(maxWaitMs: Int = 600, settleSeconds: CFAbsoluteTime = 0.22) {
        let deadline = CFAbsoluteTimeGetCurrent() + Double(maxWaitMs) / 1000.0
        while true {
            let now = CFAbsoluteTimeGetCurrent()
            if now >= deadline { return }
            let yieldNow = stateLock.withLock {
                Self.shouldYieldForPhysicalMouse(
                    now: now,
                    lastPhysicalMoveAt: lastPhysicalMouseAt,
                    isButtonDown: isPhysicalButtonDown,
                    buttonDownAt: physicalButtonDownAt,
                    settleSeconds: settleSeconds
                )
            }
            if !yieldNow { return }
            usleep(30_000)
        }
    }

    /// Layer 1: Try clicking a standard macOS UI control via Accessibility without moving the cursor.
    private func tryAXPress(at point: CGPoint) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              var current = hitRef else {
            return false
        }
        let selfPID = getpid()
        for _ in 0..<4 {
            var pid: pid_t = 0
            if AXUIElementGetPid(current, &pid) == .success, pid == selfPID {
                return false
            }
            var roleVal: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &roleVal) == .success)
                ? (roleVal as? String)
                : nil

            if Self.isReliableAXPressRole(role) {
                var enabledVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, kAXEnabledAttribute as CFString, &enabledVal) == .success,
                   let enabled = enabledVal as? Bool, !enabled {
                    return false
                }
                var actionsRef: CFArray?
                if AXUIElementCopyActionNames(current, &actionsRef) == .success,
                   let actions = actionsRef as? [String],
                   actions.contains(kAXPressAction as String) {
                    if AXUIElementPerformAction(current, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }

            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parent = parentVal,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                break
            }
            current = parent as! AXUIElement
        }
        return false
    }

    /// Parse wire command line generated by `skydive_session.py`.
    public static func parse(line: String) -> WireGUIAction? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let verb = parts[0].lowercased()
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch verb {
        case "move":
            let nums = rest.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 2 else { return nil }
            return .move(x: nums[0], y: nums[1])

        case "click":
            let tokens = rest.split(separator: " ")
            guard tokens.count >= 2, let x = Double(tokens[0]), let y = Double(tokens[1]) else { return nil }
            let btn = tokens.count >= 3 ? tokens[2].lowercased() : "left"
            return .click(x: x, y: y, button: btn, clicks: 1)

        case "double":
            let nums = rest.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 2 else { return nil }
            return .click(x: nums[0], y: nums[1], button: "left", clicks: 2)

        case "drag":
            let nums = rest.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 4 else { return nil }
            return .drag(x1: nums[0], y1: nums[1], x2: nums[2], y2: nums[3])

        case "scroll":
            let nums = rest.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 4 else { return nil }
            return .scroll(x: nums[0], y: nums[1], dx: Int32(nums[2]), dy: Int32(nums[3]))

        case "type":
            return .typeText(decodeJSONStringOrLiteral(rest))

        case "press":
            let keys = rest.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            guard !keys.isEmpty else { return nil }
            return .press(keys: keys)

        case "wait":
            let ms = Int(rest) ?? 200
            return .wait(milliseconds: max(0, min(10_000, ms)))

        case "done":
            return .done(decodeJSONStringOrLiteral(rest))

        default:
            return nil
        }
    }

    /// Map frame-space coordinates `(x, y)` in `frameSize` to macOS logical display coordinates.
    public static func mapToDisplayPoint(
        x: Double,
        y: Double,
        frameSize: CGSize,
        displayBounds: CGRect
    ) -> CGPoint {
        guard frameSize.width > 0, frameSize.height > 0 else {
            return CGPoint(
                x: displayBounds.origin.x + min(max(0, x), displayBounds.width),
                y: displayBounds.origin.y + min(max(0, y), displayBounds.height)
            )
        }
        let nx = min(max(0.0, x / Double(frameSize.width)), 1.0)
        let ny = min(max(0.0, y / Double(frameSize.height)), 1.0)
        return CGPoint(
            x: displayBounds.origin.x + nx * Double(displayBounds.width),
            y: displayBounds.origin.y + ny * Double(displayBounds.height)
        )
    }

    public func execute(
        command: IncomingCommand,
        frameSize: CGSize,
        displayId: CGDirectDisplayID
    ) async -> CommandOutcome {
        guard let action = Self.parse(line: command.line) else {
            return CommandOutcome(cmdId: command.cmdId, ok: false, error: "unsupported_command: \(command.line)")
        }

        if case .done = action {
            return CommandOutcome(cmdId: command.cmdId, ok: true)
        }
        if case .wait(let ms) = action {
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            return CommandOutcome(cmdId: command.cmdId, ok: true)
        }
        if command.mode == "dry-run" {
            return CommandOutcome(cmdId: command.cmdId, ok: true)
        }
        guard AXIsProcessTrusted() else {
            return CommandOutcome(cmdId: command.cmdId, ok: false, error: "accessibility_not_granted")
        }

        let targetDisplay = command.displayId.map { CGDirectDisplayID($0) } ?? displayId
        let bounds = CGDisplayBounds(targetDisplay)

        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInteractive).async {
                let err = self.performQuartz(action: action, frameSize: frameSize, bounds: bounds)
                cont.resume(returning: CommandOutcome(cmdId: command.cmdId, ok: err == nil, error: err))
            }
        }
    }

    private func performQuartz(action: WireGUIAction, frameSize: CGSize, bounds: CGRect) -> String? {
        let nonIntrusive = nonIntrusiveCursorMode

        switch action {
        case .move(let x, let y):
            // In non-intrusive mode, virtual cursor overlay visualizes movement without hijacking the real pointer.
            if nonIntrusive {
                return nil
            }
            let pt = Self.mapToDisplayPoint(x: x, y: y, frameSize: frameSize, displayBounds: bounds)
            postMouse(.mouseMoved, at: pt, button: .left)
            return nil

        case .click(let x, let y, let btn, let clicks):
            let rawPt = Self.mapToDisplayPoint(x: x, y: y, frameSize: frameSize, displayBounds: bounds)
            let pt: CGPoint = (btn == "left")
                ? withSyntheticPassThrough(points: [rawPt]) { snapPointToNearbyAXControl(rawPt) }
                : rawPt
            if nonIntrusive && btn == "left" && clicks == 1 {
                let handledByAX = withSyntheticPassThrough(points: [pt]) {
                    tryAXPress(at: pt)
                }
                if handledByAX {
                    return nil
                }
            }
            let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) = {
                switch btn {
                case "right": return (.rightMouseDown, .rightMouseUp, .right)
                case "middle": return (.otherMouseDown, .otherMouseUp, .center)
                default: return (.leftMouseDown, .leftMouseUp, .left)
                }
            }()
            if nonIntrusive {
                waitForPhysicalMouseIdle()
                return withSyntheticPassThrough(points: [pt]) {
                    let savedPos = CGEvent(source: nil)?.location
                    CGAssociateMouseAndMouseCursorPosition(0)
                    defer {
                        if let savedPos {
                            CGWarpMouseCursorPosition(savedPos)
                        }
                        CGAssociateMouseAndMouseCursorPosition(1)
                    }
                    CGWarpMouseCursorPosition(pt)
                    usleep(8_000)
                    for clickIndex in 1...max(1, clicks) {
                        postMouse(downType, at: pt, button: cgBtn, clickState: Int64(clickIndex))
                        usleep(18_000)
                        postMouse(upType, at: pt, button: cgBtn, clickState: Int64(clickIndex))
                        if clickIndex < clicks { usleep(40_000) }
                    }
                    usleep(6_000)
                    return nil
                }
            }
            return withSyntheticPassThrough(points: [pt]) {
                postMouse(.mouseMoved, at: pt, button: .left)
                usleep(12_000)
                for clickIndex in 1...max(1, clicks) {
                    postMouse(downType, at: pt, button: cgBtn, clickState: Int64(clickIndex))
                    usleep(22_000)
                    postMouse(upType, at: pt, button: cgBtn, clickState: Int64(clickIndex))
                    if clickIndex < clicks { usleep(45_000) }
                }
                return nil
            }

        case .drag(let x1, let y1, let x2, let y2):
            let p1 = Self.mapToDisplayPoint(x: x1, y: y1, frameSize: frameSize, displayBounds: bounds)
            let p2 = Self.mapToDisplayPoint(x: x2, y: y2, frameSize: frameSize, displayBounds: bounds)
            if nonIntrusive {
                waitForPhysicalMouseIdle()
            }
            return withSyntheticPassThrough(points: [p1, p2]) {
                let savedPos = nonIntrusive ? CGEvent(source: nil)?.location : nil
                postMouse(.mouseMoved, at: p1, button: .left)
                usleep(15_000)
                postMouse(.leftMouseDown, at: p1, button: .left)
                usleep(25_000)
                let steps = 16
                for i in 1...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let cur = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
                    postMouse(.leftMouseDragged, at: cur, button: .left)
                    usleep(8_000)
                }
                postMouse(.leftMouseUp, at: p2, button: .left)
                if let savedPos {
                    usleep(8_000)
                    CGWarpMouseCursorPosition(savedPos)
                }
                return nil
            }

        case .scroll(let x, let y, let dx, let dy):
            let pt = Self.mapToDisplayPoint(x: x, y: y, frameSize: frameSize, displayBounds: bounds)
            if nonIntrusive {
                waitForPhysicalMouseIdle()
                return withSyntheticPassThrough(points: [pt]) {
                    let savedPos = CGEvent(source: nil)?.location
                    CGAssociateMouseAndMouseCursorPosition(0)
                    defer {
                        if let savedPos {
                            CGWarpMouseCursorPosition(savedPos)
                        }
                        CGAssociateMouseAndMouseCursorPosition(1)
                    }
                    CGWarpMouseCursorPosition(pt)
                    usleep(6_000)
                    if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                        ev.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                        ev.post(tap: .cghidEventTap)
                    }
                    usleep(6_000)
                    return nil
                }
            }
            return withSyntheticPassThrough(points: [pt]) {
                postMouse(.mouseMoved, at: pt, button: .left)
                usleep(10_000)
                if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                    ev.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                    ev.post(tap: .cghidEventTap)
                }
                return nil
            }

        case .typeText(let text):
            let utf16 = Array(text.utf16)
            // Post in small chunks so macOS apps receive long CJK/Unicode strings reliably
            var offset = 0
            while offset < utf16.count {
                let end = min(utf16.count, offset + 16)
                var chunk = Array(utf16[offset..<end])
                if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                    down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    down.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                    up.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                    down.post(tap: .cghidEventTap)
                    usleep(6_000)
                    up.post(tap: .cghidEventTap)
                }
                offset = end
                usleep(10_000)
            }
            return nil

        case .press(let keys):
            var flags: CGEventFlags = []
            var mainKey: String?
            for k in keys {
                switch k {
                case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
                case "ctrl", "control": flags.insert(.maskControl)
                case "alt", "opt", "option": flags.insert(.maskAlternate)
                case "shift": flags.insert(.maskShift)
                default: mainKey = k
                }
            }
            guard let keyName = mainKey, let code = Self.keycodeMap[keyName] else {
                return "unknown_key: \(keys.joined(separator: "+"))"
            }
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                down.flags = flags
                up.flags = flags
                down.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
                down.post(tap: .cghidEventTap)
                usleep(20_000)
                up.post(tap: .cghidEventTap)
            }
            return nil

        case .wait, .done:
            return nil
        }
    }

    private func postMouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.eventSourceUserData, value: MiniSkydiveConstants.syntheticEventTag)
        if clickState > 1 {
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        ev.post(tap: .cghidEventTap)
    }

    private static func decodeJSONStringOrLiteral(_ raw: String) -> String {
        if let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            return decoded
        }
        if raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }
}
