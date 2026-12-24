import AppKit
import Foundation
import SwiftUI

/// Core identifiers and defaults shared across MiniSkydiveKit and MiniSkydiveApp.
public enum MiniSkydiveConstants {
    public static let appName = "MiniSkydive"
    public static let clientName = "MiniSkydive.app/1.0"
    public static let defaultBrainWSURL = "ws://127.0.0.1:8790/v1/session"
    public static let defaultBrainHTTPURL = "http://127.0.0.1:8790"
    /// Tag attached to `kCGEventSourceUserData` on every synthetic input event so our global
    /// keyboard monitor distinguishes agent actions from physical user input.
    public static let syntheticEventTag: Int64 = 0x05C7_D1FE
    public static let escapeKeyCode: UInt16 = 53
}

/// Kept as concise alias for Metal ink shortcut monitor.
enum Keys {
    static let escapeKeyCode: UInt16 = MiniSkydiveConstants.escapeKeyCode
}

/// Kept as concise alias for Metal ink shortcut monitor.
enum MiniSkydive {
    static let eventTag: Int64 = MiniSkydiveConstants.syntheticEventTag
}

// MARK: - Connection & Agent Phase

public enum ConnectionStatus: String, Equatable, Sendable {
    case offline
    case connecting
    case connected
    case unreachable
}

public enum AgentPhase: String, Equatable, Sendable {
    case idle
    case listening
    case working
    case paused
    case error

    public var displayTitle: String {
        switch self {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .working: return "Working"
        case .paused: return "Paused"
        case .error: return "Error"
        }
    }
}

public struct DisplayDescriptor: Codable, Equatable, Sendable {
    public let id: Int
    public let width: Int
    public let height: Int
    public let scale: Double

    public init(id: Int, width: Int, height: Int, scale: Double) {
        self.id = id
        self.width = width
        self.height = height
        self.scale = scale
    }
}

public struct TaskRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var state: String // "active" | "done" | "stopped"
    public var notes: [String]
    public var updatedAt: Date

    public init(id: String, title: String, state: String, notes: [String] = [], updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.state = state
        self.notes = notes
        self.updatedAt = updatedAt
    }

    public var isActive: Bool { state == "active" }
}

public struct LiveBubble: Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let isTranscript: Bool
    public let isFinal: Bool
    public let usesScreenCaption: Bool

    public init(
        id: UUID = UUID(),
        text: String,
        isTranscript: Bool = false,
        isFinal: Bool = true,
        usesScreenCaption: Bool = false
    ) {
        self.id = id
        self.text = text
        self.isTranscript = isTranscript
        self.isFinal = isFinal
        self.usesScreenCaption = usesScreenCaption
    }
}

// MARK: - Ink Palette & Overlay Tool Types

public enum InkToolKind: String, CaseIterable, Equatable, Sendable {
    case pen
    case marker
}

public enum FloatingIndicatorStyle: String, CaseIterable, Equatable, Sendable {
    case orb
    case bar
}

public enum InkPalette {
    public static let names: [String] = [
        "coral", "amber", "sky", "mint", "violet", "white", "ink",
    ]

    public static func color(_ rawName: String?) -> NSColor {
        let name = (rawName ?? "coral").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.first == "#", name.count == 7, let hex = UInt32(name.dropFirst(), radix: 16) {
            return NSColor(hex: hex)
        }
        switch name {
        case "coral": return NSColor(hex: 0xFF685C)
        case "amber", "yellow", "gold": return NSColor(hex: 0xFFD451)
        case "sky", "blue", "cyan", "teal": return NSColor(hex: 0x45B8FF)
        case "mint", "green", "emerald", "lime": return NSColor(hex: 0x43DCA4)
        case "violet", "purple", "indigo": return NSColor(hex: 0xAC8BFF)
        case "white", "cream": return .white
        case "ink", "black", "navy": return NSColor(hex: 0x162235)
        case "gray", "grey", "silver": return NSColor(hex: 0x94A3B8)
        case "red", "crimson", "maroon": return NSColor(hex: 0xFF4149)
        case "pink", "rose", "magenta": return NSColor(hex: 0xFF78AE)
        case "orange", "peach": return NSColor(hex: 0xFF923F)
        case "brown", "chocolate", "tan", "beige": return NSColor(hex: 0xA16207)
        default: return NSColor(hex: 0xFF685C)
        }
    }

    public static func swiftUIColor(_ rawName: String?) -> Color {
        Color(nsColor: color(rawName))
    }
}

public extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}

// MARK: - Wire Payloads

public struct IncomingCommand: Equatable, Sendable {
    public let cmdId: String
    public let line: String
    public let frameSeq: UInt32
    public let mode: String
    public let displayId: Int?

    public init(cmdId: String, line: String, frameSeq: UInt32, mode: String, displayId: Int?) {
        self.cmdId = cmdId
        self.line = line
        self.frameSeq = frameSeq
        self.mode = mode
        self.displayId = displayId
    }
}

public struct CommandOutcome: Equatable, Sendable {
    public let cmdId: String
    public let ok: Bool
    public let error: String?

    public init(cmdId: String, ok: Bool, error: String? = nil) {
        self.cmdId = cmdId
        self.ok = ok
        self.error = error
    }
}

public struct InkDrawInstruction: Equatable, Sendable {
    public let shape: String
    public let color: String?
    public let ttlMs: Int?
    public let text: String?
    public let points: [[Double]]
    public let normPoints: [[Double]]
    public let frameWidth: Double
    public let frameHeight: Double
    public let width: Double?
    public let x: Double?
    public let y: Double?
    public let nx: Double?
    public let ny: Double?
    public let bg: Bool

    public init(
        shape: String,
        color: String? = nil,
        ttlMs: Int? = nil,
        text: String? = nil,
        points: [[Double]] = [],
        normPoints: [[Double]] = [],
        frameWidth: Double = 0,
        frameHeight: Double = 0,
        width: Double? = nil,
        x: Double? = nil,
        y: Double? = nil,
        nx: Double? = nil,
        ny: Double? = nil,
        bg: Bool = true
    ) {
        self.shape = shape
        self.color = color
        self.ttlMs = ttlMs
        self.text = text
        self.points = points
        self.normPoints = normPoints
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.width = width
        self.x = x
        self.y = y
        self.nx = nx
        self.ny = ny
        self.bg = bg
    }
}

public struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String // CoreAudio UID
    public let name: String
    public let deviceID: UInt32

    public init(id: String, name: String, deviceID: UInt32) {
        self.id = id
        self.name = name
        self.deviceID = deviceID
    }
}

public struct ShortcutBinding: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    // Carbon modifier masks (matching Carbon.HIToolbox: cmdKey=256, shiftKey=512, optionKey=2048, controlKey=4096)
    public static let cmdMask: UInt32 = 1 << 8
    public static let shiftMask: UInt32 = 1 << 9
    public static let optionMask: UInt32 = 1 << 11
    public static let controlMask: UInt32 = 1 << 12

    public static let defaultToggleVoice = ShortcutBinding(keyCode: 49, carbonModifiers: controlMask) // ⌃Space
    public static let defaultToggleBar = ShortcutBinding(keyCode: 49, carbonModifiers: optionMask)    // ⌥Space
    public static let defaultToggleDraw = ShortcutBinding(keyCode: 2, carbonModifiers: optionMask)    // ⌥D

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= controlMask }
        if flags.contains(.option) { mask |= optionMask }
        if flags.contains(.shift) { mask |= shiftMask }
        if flags.contains(.command) { mask |= cmdMask }
        return mask
    }

    public var displayString: String {
        var parts = ""
        if (carbonModifiers & Self.controlMask) != 0 { parts += "⌃" }
        if (carbonModifiers & Self.optionMask) != 0 { parts += "⌥" }
        if (carbonModifiers & Self.shiftMask) != 0 { parts += "⇧" }
        if (carbonModifiers & Self.cmdMask) != 0 { parts += "⌘" }
        parts += Self.keyLabel(for: keyCode)
        return parts
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "Esc"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key\(keyCode)"
        }
    }
}

public struct BackendRuntimeConfig: Equatable, Sendable {
    // LLM
    public var llmDialect: String
    public var llmBaseURL: String
    public var llmModel: String
    public var llmHasToken: Bool
    public var llmTimeoutS: Double
    public var llmActionMaxTokens: Int
    public var llmActionReasoningEffort: String
    public var llmActionThinkingBudget: Int
    public var llmReflectMaxTokens: Int
    public var llmReflectReasoningEffort: String
    public var llmReflectThinkingBudget: Int
    public var llmFallbackBaseURL: String
    public var llmFallbackModel: String
    public var llmHasFallbackToken: Bool

    // ASR
    public var asrMode: String
    public var asrEndpoint: String
    public var asrModel: String
    public var asrHasToken: Bool
    public var asrLanguage: String
    public var asrTimeoutS: Double
    public var asrVolcEndpoint: String
    public var asrVolcResourceId: String
    public var asrHasVolcApiKey: Bool
    public var asrVolcEndWindowSizeMs: Int
    public var asrVolcForceToSpeechMs: Int
    public var asrVolcEnableNonstream: Bool
    public var asrVolcIdleDisconnectS: Double

    // VAD
    public var vadBackend: String
    public var vadSileroThreshold: Double
    public var vadSpeechDbfs: Double
    public var vadStartMs: Int
    public var vadHangoverMs: Int
    public var vadStreamingPartial: Bool
    public var vadPartialMinMs: Int
    public var vadPartialIntervalMs: Int

    // Agent & Capture
    public var virtualCursor: Bool
    public var captureMaxEdge: Int
    public var captureJpegQuality: Int
    public var agentCoordSpace: String
    public var agentReflectMode: String
    public var agentMaxStepsPerTask: Int
    public var agentFastBurstMaxSteps: Int
    public var agentPostActionSettleMs: Int
    public var agentAutoCaptureScreen: Bool
    public var agentProactiveScreenWatch: Bool
    public var agentWatchMinIntervalS: Double
    public var agentWatchMinChangeRatio: Double
    public var agentWatchPostActionCooldownS: Double
    public var agentActiveStreamMinIntervalS: Double
    public var agentActiveStreamMinChangeRatio: Double
    public var agentThinkFrameIntervalMs: Int
    public var agentEarlyActionOnPartial: Bool
    public var agentEarlyActionMinChars: Int
    public var agentEarlyActionMaxPerUtterance: Int
    public var agentAllowSlowBash: Bool
    public var agentSlowBashTimeoutS: Double
    public var agentSlowMaxToolRounds: Int

    // Context & Memory
    public var contextMaxTokens: Int
    public var contextReserveOutputTokens: Int
    public var contextEvictHighRatio: Double
    public var contextRolloverIdleRatio: Double
    public var contextEvictTargetRatio: Double
    public var contextCompactEvictedSummary: Bool
    public var contextPrefillOnRollover: Bool
    public var contextPersistentDesktopMemory: Bool
    public var contextRestoreRecentMemory: Bool
    public var contextRunsDir: String

    public init(
        llmDialect: String = "deepseek",
        llmBaseURL: String = "",
        llmModel: String = "",
        llmHasToken: Bool = false,
        llmTimeoutS: Double = 60.0,
        llmActionMaxTokens: Int = 768,
        llmActionReasoningEffort: String = "none",
        llmActionThinkingBudget: Int = 0,
        llmReflectMaxTokens: Int = 6144,
        llmReflectReasoningEffort: String = "low",
        llmReflectThinkingBudget: Int = 0,
        llmFallbackBaseURL: String = "",
        llmFallbackModel: String = "",
        llmHasFallbackToken: Bool = false,
        asrMode: String = "local",
        asrEndpoint: String = "https://api.siliconflow.cn/v1/audio/transcriptions",
        asrModel: String = "FunAudioLLM/SenseVoiceSmall",
        asrHasToken: Bool = false,
        asrLanguage: String = "",
        asrTimeoutS: Double = 15.0,
        asrVolcEndpoint: String = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
        asrVolcResourceId: String = "volc.seedasr.sauc.duration",
        asrHasVolcApiKey: Bool = false,
        asrVolcEndWindowSizeMs: Int = 700,
        asrVolcForceToSpeechMs: Int = 1000,
        asrVolcEnableNonstream: Bool = true,
        asrVolcIdleDisconnectS: Double = 4.0,
        vadBackend: String = "silero",
        vadSileroThreshold: Double = 0.50,
        vadSpeechDbfs: Double = -50.0,
        vadStartMs: Int = 90,
        vadHangoverMs: Int = 300,
        vadStreamingPartial: Bool = true,
        vadPartialMinMs: Int = 300,
        vadPartialIntervalMs: Int = 250,
        virtualCursor: Bool = true,
        captureMaxEdge: Int = 1280,
        captureJpegQuality: Int = 60,
        agentCoordSpace: String = "pixel",
        agentReflectMode: String = "always",
        agentMaxStepsPerTask: Int = 36,
        agentFastBurstMaxSteps: Int = 12,
        agentPostActionSettleMs: Int = 180,
        agentAutoCaptureScreen: Bool = true,
        agentProactiveScreenWatch: Bool = true,
        agentWatchMinIntervalS: Double = 0.6,
        agentWatchMinChangeRatio: Double = 0.03,
        agentWatchPostActionCooldownS: Double = 0.8,
        agentActiveStreamMinIntervalS: Double = 0.12,
        agentActiveStreamMinChangeRatio: Double = 0.012,
        agentThinkFrameIntervalMs: Int = 220,
        agentEarlyActionOnPartial: Bool = true,
        agentEarlyActionMinChars: Int = 3,
        agentEarlyActionMaxPerUtterance: Int = 5,
        agentAllowSlowBash: Bool = true,
        agentSlowBashTimeoutS: Double = 30.0,
        agentSlowMaxToolRounds: Int = 12,
        contextMaxTokens: Int = 131072,
        contextReserveOutputTokens: Int = 4096,
        contextEvictHighRatio: Double = 0.90,
        contextRolloverIdleRatio: Double = 0.85,
        contextEvictTargetRatio: Double = 0.50,
        contextCompactEvictedSummary: Bool = true,
        contextPrefillOnRollover: Bool = true,
        contextPersistentDesktopMemory: Bool = true,
        contextRestoreRecentMemory: Bool = true,
        contextRunsDir: String = ""
    ) {
        self.llmDialect = llmDialect
        self.llmBaseURL = llmBaseURL
        self.llmModel = llmModel
        self.llmHasToken = llmHasToken
        self.llmTimeoutS = llmTimeoutS
        self.llmActionMaxTokens = llmActionMaxTokens
        self.llmActionReasoningEffort = llmActionReasoningEffort
        self.llmActionThinkingBudget = llmActionThinkingBudget
        self.llmReflectMaxTokens = llmReflectMaxTokens
        self.llmReflectReasoningEffort = llmReflectReasoningEffort
        self.llmReflectThinkingBudget = llmReflectThinkingBudget
        self.llmFallbackBaseURL = llmFallbackBaseURL
        self.llmFallbackModel = llmFallbackModel
        self.llmHasFallbackToken = llmHasFallbackToken
        self.asrMode = asrMode
        self.asrEndpoint = asrEndpoint
        self.asrModel = asrModel
        self.asrHasToken = asrHasToken
        self.asrLanguage = asrLanguage
        self.asrTimeoutS = asrTimeoutS
        self.asrVolcEndpoint = asrVolcEndpoint
        self.asrVolcResourceId = asrVolcResourceId
        self.asrHasVolcApiKey = asrHasVolcApiKey
        self.asrVolcEndWindowSizeMs = asrVolcEndWindowSizeMs
        self.asrVolcForceToSpeechMs = asrVolcForceToSpeechMs
        self.asrVolcEnableNonstream = asrVolcEnableNonstream
        self.asrVolcIdleDisconnectS = asrVolcIdleDisconnectS
        self.vadBackend = vadBackend
        self.vadSileroThreshold = vadSileroThreshold
        self.vadSpeechDbfs = vadSpeechDbfs
        self.vadStartMs = vadStartMs
        self.vadHangoverMs = vadHangoverMs
        self.vadStreamingPartial = vadStreamingPartial
        self.vadPartialMinMs = vadPartialMinMs
        self.vadPartialIntervalMs = vadPartialIntervalMs
        self.virtualCursor = virtualCursor
        self.captureMaxEdge = captureMaxEdge
        self.captureJpegQuality = captureJpegQuality
        self.agentCoordSpace = agentCoordSpace
        self.agentReflectMode = agentReflectMode
        self.agentMaxStepsPerTask = agentMaxStepsPerTask
        self.agentFastBurstMaxSteps = agentFastBurstMaxSteps
        self.agentPostActionSettleMs = agentPostActionSettleMs
        self.agentAutoCaptureScreen = agentAutoCaptureScreen
        self.agentProactiveScreenWatch = agentProactiveScreenWatch
        self.agentWatchMinIntervalS = agentWatchMinIntervalS
        self.agentWatchMinChangeRatio = agentWatchMinChangeRatio
        self.agentWatchPostActionCooldownS = agentWatchPostActionCooldownS
        self.agentActiveStreamMinIntervalS = agentActiveStreamMinIntervalS
        self.agentActiveStreamMinChangeRatio = agentActiveStreamMinChangeRatio
        self.agentThinkFrameIntervalMs = agentThinkFrameIntervalMs
        self.agentEarlyActionOnPartial = agentEarlyActionOnPartial
        self.agentEarlyActionMinChars = agentEarlyActionMinChars
        self.agentEarlyActionMaxPerUtterance = agentEarlyActionMaxPerUtterance
        self.agentAllowSlowBash = agentAllowSlowBash
        self.agentSlowBashTimeoutS = agentSlowBashTimeoutS
        self.agentSlowMaxToolRounds = agentSlowMaxToolRounds
        self.contextMaxTokens = contextMaxTokens
        self.contextReserveOutputTokens = contextReserveOutputTokens
        self.contextEvictHighRatio = contextEvictHighRatio
        self.contextRolloverIdleRatio = contextRolloverIdleRatio
        self.contextEvictTargetRatio = contextEvictTargetRatio
        self.contextCompactEvictedSummary = contextCompactEvictedSummary
        self.contextPrefillOnRollover = contextPrefillOnRollover
        self.contextPersistentDesktopMemory = contextPersistentDesktopMemory
        self.contextRestoreRecentMemory = contextRestoreRecentMemory
        self.contextRunsDir = contextRunsDir
    }
}

// MARK: - Media Binary Framing (>BdI)

public enum MediaChannel: UInt8, Sendable {
    case jpegFrame = 1
    case pcm24kMono = 2
}

public enum MediaPacketCodec {
    public static let headerByteCount = 13

    /// Encode big-endian `>BdI` (1 byte channel + 8 byte IEEE754 double timestamp + 4 byte uint32 seq) + payload.
    public static func encode(channel: MediaChannel, timestamp: Double, sequence: UInt32, payload: Data) -> Data {
        var out = Data(capacity: headerByteCount + payload.count)
        out.append(channel.rawValue)
        var tsBits = timestamp.bitPattern.bigEndian
        withUnsafeBytes(of: &tsBits) { out.append(contentsOf: $0) }
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    public static func decodeHeader(_ data: Data) -> (channel: UInt8, timestamp: Double, sequence: UInt32)? {
        guard data.count >= headerByteCount else { return nil }
        let ch = data[data.startIndex]
        var tsBits: UInt64 = 0
        for i in 0..<8 {
            tsBits = (tsBits << 8) | UInt64(data[data.startIndex + 1 + i])
        }
        var seq: UInt32 = 0
        for i in 0..<4 {
            seq = (seq << 8) | UInt32(data[data.startIndex + 9 + i])
        }
        return (ch, Double(bitPattern: tsBits), seq)
    }
}
