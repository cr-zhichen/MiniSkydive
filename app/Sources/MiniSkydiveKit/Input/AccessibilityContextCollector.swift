import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Compact interactive UI element discovered via macOS Accessibility in the frontmost window.
public struct AXUIElementHint: Equatable, Sendable {
    public let role: String
    public let label: String
    public let nx: Double
    public let ny: Double

    public init(role: String, label: String, nx: Double, ny: Double) {
        self.role = role
        self.label = label
        self.nx = nx
        self.ny = ny
    }

    public func toWireDict() -> [String: Any] {
        [
            "role": role,
            "label": label,
            "nx": (nx * 10000).rounded() / 10000,
            "ny": (ny * 10000).rounded() / 10000,
        ]
    }
}

public struct AXWindowSnapshot: Equatable, Sendable {
    public let appName: String
    public let displayId: Int
    public let elements: [AXUIElementHint]

    public init(appName: String, displayId: Int, elements: [AXUIElementHint]) {
        self.appName = appName
        self.displayId = displayId
        self.elements = elements
    }
}

/// Fast, bounded macOS Accessibility tree collector for the frontmost window.
/// Produces exact center coordinates of visible interactive controls (buttons, links, inputs, tabs)
/// so vision models can ground first clicks with 0px error instead of estimating pixels visually.
public final class AccessibilityContextCollector: @unchecked Sendable {
    private static let roleLabels: [String: String] = [
        kAXButtonRole as String: "button",
        kAXPopUpButtonRole as String: "button",
        kAXMenuButtonRole as String: "button",
        "AXToolbarButton": "button",
        "AXDockItem": "button",
        "AXLink": "link",
        kAXTextFieldRole as String: "input",
        kAXTextAreaRole as String: "input",
        "AXSearchField": "input",
        kAXComboBoxRole as String: "input",
        "AXTab": "tab",
        kAXRadioButtonRole as String: "tab",
        kAXCheckBoxRole as String: "checkbox",
        kAXMenuItemRole as String: "menuitem",
        kAXMenuBarItemRole as String: "menuitem",
        kAXDisclosureTriangleRole as String: "toggle",
    ]

    private let lock = NSLock()
    private var enabledManualAXPids: Set<pid_t> = []
    private var lastCollectAt: CFAbsoluteTime = 0
    private var cachedSnapshot: AXWindowSnapshot?

    public init() {}

    public static func shortRoleName(for axRole: String?) -> String? {
        guard let axRole else { return nil }
        return roleLabels[axRole]
    }

    /// Collect interactive elements from the frontmost app's focused window on `displayId`.
    /// Throttled by `minIntervalSeconds` (pass `0` to force a fresh snapshot, e.g. on post-action capture).
    public func collectSnapshot(
        displayId: CGDirectDisplayID,
        minIntervalSeconds: CFAbsoluteTime = 0.5
    ) -> AXWindowSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let now = CFAbsoluteTimeGetCurrent()
        if minIntervalSeconds > 0 {
            let cached: AXWindowSnapshot? = lock.withLock {
                if let snap = cachedSnapshot,
                   snap.displayId == Int(displayId),
                   (now - lastCollectAt) < minIntervalSeconds {
                    return snap
                }
                return nil
            }
            if let cached { return cached }
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = frontApp.processIdentifier
        if pid == getpid() { return nil }
        let appName = frontApp.localizedName ?? frontApp.bundleIdentifier ?? "App"

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.03)

        // Unlock web/Electron accessibility trees (Chrome, Edge, VS Code, Antigravity) once per process.
        let needManualAX = lock.withLock { enabledManualAXPids.insert(pid).inserted }
        if needManualAX {
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let bounds = CGDisplayBounds(displayId)
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        guard let rootWindow = focusedOrFirstWindow(of: appEl) else { return nil }

        let deadline = CFAbsoluteTimeGetCurrent() + 0.035
        let maxNodes = 350
        let maxDepth = 10
        let maxElements = 45

        var visited = 0
        var queue: [(AXUIElement, Int)] = [(rootWindow, 0)]
        var head = 0
        var results: [AXUIElementHint] = []
        var seenKeys: Set<String> = []

        while head < queue.count, visited < maxNodes, results.count < maxElements {
            if (visited & 7) == 0, CFAbsoluteTimeGetCurrent() >= deadline {
                break
            }
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttr(el, kAXRoleAttribute as CFString)
            if let shortRole = Self.shortRoleName(for: role),
               let frame = copyFrame(el),
               isReasonableElementRect(frame, in: bounds),
               isEnabled(el) {
                let label = extractLabel(el, shortRole: shortRole)
                if !label.isEmpty || shortRole == "input" {
                    let finalLabel = label.isEmpty ? "input" : label
                    let nx = min(max(0.0, Double(frame.midX - bounds.minX) / Double(bounds.width)), 1.0)
                    let ny = min(max(0.0, Double(frame.midY - bounds.minY) / Double(bounds.height)), 1.0)
                    let key = "\(shortRole)|\(finalLabel)|\(Int(frame.midX / 10))|\(Int(frame.midY / 10))"
                    if seenKeys.insert(key).inserted {
                        results.append(AXUIElementHint(role: shortRole, label: finalLabel, nx: nx, ny: ny))
                    }
                }
            }

            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    // Cap huge tables/lists per container so one list doesn't starve the rest of the window.
                    let limit = min(children.count, 40)
                    for i in 0..<limit {
                        queue.append((children[i], depth + 1))
                    }
                }
            }
        }

        let snap = AXWindowSnapshot(appName: appName, displayId: Int(displayId), elements: results)
        lock.withLock {
            cachedSnapshot = snap
            lastCollectAt = CFAbsoluteTimeGetCurrent()
        }
        return snap
    }

    private func focusedOrFirstWindow(of appEl: AXUIElement) -> AXUIElement? {
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let w = winRef,
           CFGetTypeID(w) == AXUIElementGetTypeID() {
            return (w as! AXUIElement)
        }
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement],
           let first = wins.first {
            return first
        }
        return nil
    }

    private func isEnabled(_ el: AXUIElement) -> Bool {
        var val: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &val) == .success,
           let b = val as? Bool {
            return b
        }
        return true
    }

    private func isReasonableElementRect(_ rect: CGRect, in displayBounds: CGRect) -> Bool {
        guard rect.width >= 8, rect.height >= 8 else { return false }
        if rect.width > displayBounds.width * 0.92 && rect.height > displayBounds.height * 0.85 {
            return false
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return displayBounds.contains(center)
    }

    private func copyFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private func copyStringAttr(_ el: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func extractLabel(_ el: AXUIElement, shortRole: String) -> String {
        let candidates: [CFString] = (shortRole == "input")
            ? [kAXPlaceholderValueAttribute as CFString, kAXDescriptionAttribute as CFString, kAXTitleAttribute as CFString]
            : [kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString, kAXHelpAttribute as CFString, kAXValueAttribute as CFString]
        for attr in candidates {
            if let raw = copyStringAttr(el, attr) {
                let cleaned = raw
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    return cleaned.count > 42 ? String(cleaned.prefix(42)) + "…" : cleaned
                }
            }
        }
        return ""
    }
}
