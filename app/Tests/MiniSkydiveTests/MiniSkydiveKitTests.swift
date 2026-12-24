import CoreGraphics
import Foundation
import Testing
@testable import MiniSkydiveKit

@Suite("MiniSkydiveKit Clean-Room Tests")
struct MiniSkydiveKitTests {

    @Test("MediaPacketCodec encodes and decodes big-endian >BdI headers accurately")
    func mediaPacketRoundTrip() {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let encoded = MediaPacketCodec.encode(channel: .jpegFrame, timestamp: 12.345, sequence: 42, payload: payload)
        #expect(encoded.count == 13 + payload.count)

        let decoded = MediaPacketCodec.decodeHeader(encoded)
        #expect(decoded != nil)
        #expect(decoded?.channel == MediaChannel.jpegFrame.rawValue)
        #expect(abs((decoded?.timestamp ?? 0) - 12.345) < 1e-6)
        #expect(decoded?.sequence == 42)
        #expect(encoded.subdata(in: 13..<encoded.count) == payload)
    }

    @Test("BrainLauncher prefers embedded DMG Python, then legacy bootstrap, then brain.json, then ancestor venv")
    func brainLauncherResolutionOrder() {
        let allInOne = BrainLauncher.resolvePlan(
            bundlePath: "/Applications/MiniSkydive.app",
            supportDir: "/Users/test/Library/Application Support/Skydive-Agent",
            installRecord: nil,
            fileExists: { path in
                path == "/Applications/MiniSkydive.app/Contents/Resources/backend/config.toml"
                    || path == "/Applications/MiniSkydive.app/Contents/Resources/backend/python/bin/python3"
            }
        )
        #expect(allInOne?.pythonExecutable == "/Applications/MiniSkydive.app/Contents/Resources/backend/python/bin/python3")
        #expect(allInOne?.workingDirectory == "/Users/test/Library/Application Support/Skydive-Agent")
        #expect(allInOne?.bootstrapScript == nil)

        let embedded = BrainLauncher.resolvePlan(
            bundlePath: "/Applications/MiniSkydive.app",
            supportDir: "/Users/test/Library/Application Support/Skydive-Agent",
            installRecord: nil,
            fileExists: { path in
                path == "/Applications/MiniSkydive.app/Contents/Resources/backend/config.toml"
                    || path == "/Applications/MiniSkydive.app/Contents/Resources/backend/setup_runtime.sh"
            }
        )
        #expect(embedded?.pythonExecutable == "/Users/test/Library/Application Support/Skydive-Agent/venv/bin/python")
        #expect(embedded?.workingDirectory == "/Users/test/Library/Application Support/Skydive-Agent")
        #expect(embedded?.bootstrapScript == "/Applications/MiniSkydive.app/Contents/Resources/backend/setup_runtime.sh")

        let record = BrainLauncher.InstallRecord(python: "/repo/.venv/bin/python", root: "/repo")
        let fromRecord = BrainLauncher.resolvePlan(
            bundlePath: "/tmp/Other.app",
            supportDir: "/tmp/support",
            installRecord: record,
            fileExists: { path in
                path == "/repo/.venv/bin/python" || path == "/repo/config.toml"
            }
        )
        #expect(fromRecord?.pythonExecutable == "/repo/.venv/bin/python")
        #expect(fromRecord?.configPath == "/repo/config.toml")
        #expect(fromRecord?.bootstrapScript == nil)
    }

    @Test("QuartzActionExecutor parses all supported wire commands and maps Retina coordinates")
    func wireCommandParsingAndMapping() {
        #expect(QuartzActionExecutor.parse(line: "click 735 478") == .click(x: 735, y: 478, button: "left", clicks: 1))
        #expect(QuartzActionExecutor.parse(line: "click 100 200 right") == .click(x: 100, y: 200, button: "right", clicks: 1))
        #expect(QuartzActionExecutor.parse(line: "double 320 180") == .click(x: 320, y: 180, button: "left", clicks: 2))
        #expect(QuartzActionExecutor.parse(line: "drag 10 20 300 400") == .drag(x1: 10, y1: 20, x2: 300, y2: 400))
        #expect(QuartzActionExecutor.parse(line: "scroll 500 500 0 -120") == .scroll(x: 500, y: 500, dx: 0, dy: -120))
        #expect(QuartzActionExecutor.parse(line: "type \"你好 MiniSkydive\"") == .typeText("你好 MiniSkydive"))
        #expect(QuartzActionExecutor.parse(line: "press cmd+shift+p") == .press(keys: ["cmd", "shift", "p"]))
        #expect(QuartzActionExecutor.parse(line: "wait 450") == .wait(milliseconds: 450))
        #expect(QuartzActionExecutor.parse(line: "done \"all set\"") == .done("all set"))

        let pt = QuartzActionExecutor.mapToDisplayPoint(
            x: 1470, y: 956,
            frameSize: CGSize(width: 2940, height: 1912),
            displayBounds: CGRect(x: 0, y: 0, width: 1470, height: 956)
        )
        #expect(abs(pt.x - 735.0) < 0.01)
        #expect(abs(pt.y - 478.0) < 0.01)
    }

    @Test("FrameDiffEstimator detects localized visual change bounding rect")
    func frameDiffRectDetection() {
        let gridW = 16
        let gridH = 10
        let prev = [UInt8](repeating: 40, count: gridW * gridH)
        var curr = prev
        // Mutate a localized patch at (x=4..6, y=2..3)
        for y in 2...3 {
            for x in 4...6 {
                curr[y * gridW + x] = 200
            }
        }
        let rect = FrameDiffEstimator.computeChangedRect(
            previous: prev,
            current: curr,
            gridWidth: gridW,
            gridHeight: gridH,
            frameWidth: 1600,
            frameHeight: 1000
        )
        #expect(rect == [400, 200, 300, 200])

        let identical = FrameDiffEstimator.computeChangedRect(
            previous: prev,
            current: prev,
            gridWidth: gridW,
            gridHeight: gridH,
            frameWidth: 1600,
            frameHeight: 1000
        )
        #expect(identical == [0, 0, 0, 0])

        // Two tiny distant corner pixels must produce a tiny true changeRatio (< 2%), NOT a 90% bounding box
        var twoCorners = prev
        twoCorners[1 * gridW + 0] = 220
        twoCorners[(gridH - 1) * gridW + (gridW - 1)] = 220
        let cornerMetrics = FrameDiffEstimator.computeChangedMetrics(
            previous: prev,
            current: twoCorners,
            gridWidth: gridW,
            gridHeight: gridH,
            frameWidth: 1600,
            frameHeight: 1000,
            skipMenuBarRow: true
        )
        #expect(cornerMetrics.ratio > 0.0)
        #expect(cornerMetrics.ratio < 0.02)

        // Menu-bar row 0 and bottom-center Floating Bar zone must produce 0.0 ratio
        var hudOnly = prev
        hudOnly[0 * gridW + 14] = 250 // menu bar clock / ClashX speed
        hudOnly[(gridH - 1) * gridW + (gridW / 2)] = 250 // floating bar center
        let hudMetrics = FrameDiffEstimator.computeChangedMetrics(
            previous: prev,
            current: hudOnly,
            gridWidth: gridW,
            gridHeight: gridH,
            frameWidth: 1600,
            frameHeight: 1000,
            skipMenuBarRow: true
        )
        #expect(hudMetrics.ratio == 0.0)
    }

    @Test("InkDrawInstruction parses extended colors and projects Retina norm_points accurately")
    func inkParsingAndProjection() {
        let raw: [String: Any] = [
            "shape": "pen",
            "color": "emerald",
            "ttl_ms": 9000,
            "params": [
                "points": [[735, 478], [1470, 956]],
                "norm_points": [[0.25, 0.5], [0.75, 0.5]],
                "frame_w": 2940,
                "frame_h": 1912,
                "width": 5.5,
            ],
        ]
        let inst = SkydiveSessionClient.parseInkInstruction(from: raw)
        #expect(inst != nil)
        #expect(inst?.shape == "pen")
        #expect(inst?.color == "emerald")
        #expect(inst?.ttlMs == 9000)

        let projected = OverlayController.projectPoints(
            instruction: inst!,
            displaySize: CGSize(width: 1470, height: 956)
        )
        #expect(projected.count == 2)
        #expect(abs(projected[0].x - 367.5) < 0.01)
        #expect(abs(projected[0].y - 478.0) < 0.01)
        #expect(abs(projected[1].x - 1102.5) < 0.01)
        #expect(abs(projected[1].y - 478.0) < 0.01)
    }

    @Test("InkPalette resolves ink, coral, brown, and hex colors accurately without sky fallback")
    func inkPaletteColors() {
        let ink = InkPalette.color("ink").usingColorSpace(.sRGB)!
        #expect(ink.redComponent < 0.15 && ink.greenComponent < 0.20 && ink.blueComponent < 0.30)

        let coral = InkPalette.color("coral").usingColorSpace(.sRGB)!
        #expect(coral.redComponent > 0.90 && coral.greenComponent < 0.50 && coral.blueComponent < 0.45)

        let sky = InkPalette.color("sky").usingColorSpace(.sRGB)!
        #expect(abs(ink.blueComponent - sky.blueComponent) > 0.5)

        let hex = InkPalette.color("#123456").usingColorSpace(.sRGB)!
        #expect(abs(hex.redComponent - (0x12 / 255.0)) < 0.01)
        #expect(abs(hex.greenComponent - (0x34 / 255.0)) < 0.01)
        #expect(abs(hex.blueComponent - (0x56 / 255.0)) < 0.01)
    }

    @Test("MicCaptureEngine skips AVAudioEngine cleanly without crashing when no default input device exists (Issue #27)")
    func micCaptureSkipsWithoutDefaultInputDevice() {
        let engine = MicCaptureEngine(defaultInputDeviceAvailable: { false })
        var receivedError: String?
        engine.onError = { msg in
            receivedError = msg
        }

        engine.start()

        #expect(engine.isRunning == false)
        #expect(engine.voiceProcessingActive == false)
        #expect(receivedError?.contains("No default microphone input device") == true)

        // Calling stop() after skipped start must also remain a safe no-op
        engine.stop()
        #expect(engine.isRunning == false)
    }

    @Test("BackendRuntimeConfig parses full /v1/config payload across all sections")
    func parseFullRuntimeConfig() {
        let json: [String: Any] = [
            "llm": [
                "dialect": "gemini_live",
                "base_url": "https://api.example.com/v1",
                "model": "vlm-max",
                "has_api_key": true,
                "timeout_s": 90.0,
                "action_max_tokens": 1024,
                "action_reasoning_effort": "minimal",
                "action_thinking_budget": 512,
                "reflect_max_tokens": 8192,
                "reflect_reasoning_effort": "medium",
                "reflect_thinking_budget": 2048,
                "fallback_base_url": "https://fb.example.com/v1",
                "fallback_model": "vlm-fast",
                "has_fallback_api_key": true,
            ],
            "asr": [
                "mode": "http",
                "endpoint": "https://asr.example.com/v1/audio/transcriptions",
                "model": "whisper-1",
                "has_api_key": true,
                "language": "zh",
                "timeout_s": 25.0,
                "volc_endpoint": "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
                "volc_resource_id": "volc.seedasr.sauc.duration",
                "has_volc_api_key": true,
                "volc_end_window_size_ms": 800,
                "volc_force_to_speech_ms": 1200,
                "volc_enable_nonstream": true,
                "volc_idle_disconnect_s": 5.0,
            ],
            "vad": [
                "backend": "energy",
                "silero_threshold": 0.65,
                "speech_dbfs": -42.0,
                "start_ms": 120,
                "hangover_ms": 450,
                "streaming_partial": false,
                "partial_min_ms": 350,
                "partial_interval_ms": 200,
            ],
            "agent": [
                "virtual_cursor": false,
                "watch_max_edge": 1920,
                "jpeg_quality": 80,
                "coord_space": "normalized",
                "reflect_mode": "smart",
                "max_steps_per_task": 24,
                "fast_burst_max_steps": 8,
                "post_action_settle_ms": 200,
                "auto_capture_screen": false,
                "proactive_screen_watch": false,
                "watch_min_interval_s": 1.2,
                "watch_min_change_ratio": 0.05,
                "watch_post_action_cooldown_s": 1.0,
                "active_stream_min_interval_s": 0.25,
                "active_stream_min_change_ratio": 0.02,
                "think_frame_interval_ms": 300,
                "early_action_on_partial": false,
                "early_action_min_chars": 4,
                "early_action_max_per_utterance": 3,
                "allow_slow_bash": false,
                "slow_bash_timeout_s": 45.0,
                "slow_max_tool_rounds": 8,
            ],
            "context": [
                "max_tokens": 65536,
                "reserve_output_tokens": 2048,
                "evict_high_ratio": 0.88,
                "rollover_idle_ratio": 0.80,
                "evict_target_ratio": 0.45,
                "compact_evicted_summary": false,
                "prefill_on_rollover": false,
                "persistent_desktop_memory": false,
                "restore_recent_memory": false,
                "runs_dir": "/tmp/runs",
            ],
            "capture": [
                "max_edge": 1920,
                "jpeg_quality": 80,
            ],
        ]

        let cfg = SkydiveSessionClient.parseRuntimeConfig(from: json)
        #expect(cfg.llmDialect == "gemini_live")
        #expect(cfg.llmTimeoutS == 90.0)
        #expect(cfg.llmActionReasoningEffort == "minimal")
        #expect(cfg.llmActionThinkingBudget == 512)
        #expect(cfg.llmReflectReasoningEffort == "medium")
        #expect(cfg.llmReflectThinkingBudget == 2048)
        #expect(cfg.llmFallbackModel == "vlm-fast")
        #expect(cfg.llmHasFallbackToken == true)
        #expect(cfg.asrLanguage == "zh")
        #expect(cfg.asrHasVolcApiKey == true)
        #expect(cfg.asrVolcEndWindowSizeMs == 800)
        #expect(cfg.asrVolcForceToSpeechMs == 1200)
        #expect(cfg.asrVolcIdleDisconnectS == 5.0)
        #expect(cfg.vadBackend == "energy")
        #expect(cfg.vadStreamingPartial == false)
        #expect(cfg.captureMaxEdge == 1920)
        #expect(cfg.captureJpegQuality == 80)
        #expect(cfg.agentCoordSpace == "normalized")
        #expect(cfg.agentAllowSlowBash == false)
        #expect(cfg.contextMaxTokens == 65536)
        #expect(cfg.contextPersistentDesktopMemory == false)
        #expect(cfg.contextRunsDir == "/tmp/runs")
    }

    @Test("ShortcutBinding formats display strings and round-trips through Codable")
    func shortcutBindingFormattingAndCodable() throws {
        #expect(ShortcutBinding.defaultToggleVoice.displayString == "⌃Space")
        #expect(ShortcutBinding.defaultToggleBar.displayString == "⌥Space")
        #expect(ShortcutBinding.defaultToggleDraw.displayString == "⌥D")

        let custom = ShortcutBinding(
            keyCode: 40, // K
            carbonModifiers: ShortcutBinding.cmdMask | ShortcutBinding.shiftMask
        )
        #expect(custom.displayString == "⇧⌘K")

        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(ShortcutBinding.self, from: encoded)
        #expect(decoded == custom)
    }

    @Test("QuartzActionExecutor restricts AXPress to reliable control roles and yields on physical mouse input")
    func nonIntrusiveCursorHeuristics() {
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXButton") == true)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXLink") == true)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXMenuItem") == true)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXCheckBox") == true)
        // Text fields and containers must fall back to warp-click-restore so focus & coordinates work reliably.
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXTextField") == false)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXTextArea") == false)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXWebArea") == false)
        #expect(QuartzActionExecutor.isReliableAXPressRole("AXGroup") == false)
        #expect(QuartzActionExecutor.isReliableAXPressRole(nil) == false)

        let now: CFAbsoluteTime = 100.0
        #expect(QuartzActionExecutor.shouldYieldForPhysicalMouse(now: now, lastPhysicalMoveAt: 99.9, isButtonDown: false, buttonDownAt: 0) == true)
        #expect(QuartzActionExecutor.shouldYieldForPhysicalMouse(now: now, lastPhysicalMoveAt: 99.5, isButtonDown: false, buttonDownAt: 0) == false)
        #expect(QuartzActionExecutor.shouldYieldForPhysicalMouse(now: now, lastPhysicalMoveAt: 99.0, isButtonDown: true, buttonDownAt: 99.2) == true)
        // Stale button-down (>3s) never deadlocks execution
        #expect(QuartzActionExecutor.shouldYieldForPhysicalMouse(now: now, lastPhysicalMoveAt: 90.0, isButtonDown: true, buttonDownAt: 90.0) == false)
    }

    @Test("OverlayController maps Quartz global top-left points accurately across multi-monitor layouts")
    func overlayMultiMonitorCoordinateMapping() {
        // Primary display (0, 0, 1800, 1169)
        let primary = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let pTop = OverlayController.overlayLocalPoint(forQuartzGlobalPoint: CGPoint(x: 900, y: 0), displayBounds: primary)
        #expect(pTop == CGPoint(x: 900, y: 1169))
        let pBottom = OverlayController.overlayLocalPoint(forQuartzGlobalPoint: CGPoint(x: 900, y: 1169), displayBounds: primary)
        #expect(pBottom == CGPoint(x: 900, y: 0))

        // Secondary display directly ABOVE primary: Quartz origin y = -1440
        let above = CGRect(x: 0, y: -1440, width: 2560, height: 1440)
        let aTop = OverlayController.overlayLocalPoint(forQuartzGlobalPoint: CGPoint(x: 100, y: -1440), displayBounds: above)
        #expect(aTop == CGPoint(x: 100, y: 1440))
        let aBottom = OverlayController.overlayLocalPoint(forQuartzGlobalPoint: CGPoint(x: 100, y: 0), displayBounds: above)
        #expect(aBottom == CGPoint(x: 100, y: 0))

        // Secondary display to the RIGHT and vertically offset (Quartz origin x = 1800, y = -271)
        let right = CGRect(x: 1800, y: -271, width: 2560, height: 1440)
        let rMid = OverlayController.overlayLocalPoint(forQuartzGlobalPoint: CGPoint(x: 3080, y: 449), displayBounds: right)
        #expect(rMid == CGPoint(x: 1280, y: 720))
    }

    @Test("Floating indicator geometry and synthetic click-through hit detection work across displays")
    func floatingIndicatorGeometryAndPassThrough() {
        // Primary display with menu bar + notch (frame 1800x1169, visibleFrame y=52..1130)
        let primaryVisible = CGRect(x: 0, y: 52, width: 1800, height: 1078)
        let orbFrame = OverlayController.floatingPanelRect(style: .orb, visibleFrame: primaryVisible)
        #expect(orbFrame == CGRect(x: 872, y: 1078, width: 56, height: 56))
        // Expanding the top orb panel with a reply bubble keeps its top edge anchored at the exact same Y
        let orbWithReply = OverlayController.floatingPanelRect(
            style: .orb,
            visibleFrame: primaryVisible,
            orbSize: CGSize(width: 364, height: 120)
        )
        #expect(orbWithReply.maxY == orbFrame.maxY)
        #expect(orbWithReply == CGRect(x: 718, y: 1014, width: 364, height: 120))
        let barFrame = OverlayController.floatingPanelRect(style: .bar, visibleFrame: primaryVisible, barHeight: 86)
        #expect(barFrame == CGRect(x: 602, y: 70, width: 596, height: 86))

        // AppKit -> Quartz global rect conversion (primary height = 1169)
        let orbQuartz = OverlayController.quartzGlobalRect(forAppKitFrame: orbFrame, primaryScreenHeight: 1169)
        #expect(orbQuartz == CGRect(x: 872, y: 35, width: 56, height: 56))

        // Secondary display ABOVE primary: AppKit visibleFrame y = 1169..2584
        let aboveVisible = CGRect(x: 0, y: 1169, width: 2560, height: 1415)
        let aboveOrb = OverlayController.floatingPanelRect(style: .orb, visibleFrame: aboveVisible)
        let aboveOrbQuartz = OverlayController.quartzGlobalRect(forAppKitFrame: aboveOrb, primaryScreenHeight: 1169)
        #expect(aboveOrbQuartz == CGRect(x: 1252, y: -1419, width: 56, height: 56))

        // Synthetic click-through triggers only when target overlaps indicator (with margin)
        #expect(QuartzActionExecutor.shouldEnablePassThrough(for: [CGPoint(x: 900, y: 60)], panelQuartzRect: orbQuartz) == true)
        #expect(QuartzActionExecutor.shouldEnablePassThrough(for: [CGPoint(x: 864, y: 60)], panelQuartzRect: orbQuartz, margin: 10) == true)
        #expect(QuartzActionExecutor.shouldEnablePassThrough(for: [CGPoint(x: 400, y: 500)], panelQuartzRect: orbQuartz) == false)
        #expect(QuartzActionExecutor.shouldEnablePassThrough(for: [CGPoint(x: 200, y: 200), CGPoint(x: 900, y: 60)], panelQuartzRect: orbQuartz) == true)
        #expect(QuartzActionExecutor.shouldEnablePassThrough(for: [CGPoint(x: 900, y: 60)], panelQuartzRect: nil) == false)
    }

    @Test("QuartzActionExecutor AX snap picks closest reasonable interactive control and rejects huge or far targets")
    func axClickSnapAndRoleHints() {
        let origin = CGPoint(x: 500, y: 500)
        let nearbyBtn = QuartzActionExecutor.AXSnapCandidate(rect: CGRect(x: 492, y: 508, width: 32, height: 24), role: "AXButton")
        let fartherLink = QuartzActionExecutor.AXSnapCandidate(rect: CGRect(x: 515, y: 515, width: 20, height: 16), role: "AXLink")
        let hugeContainer = QuartzActionExecutor.AXSnapCandidate(rect: CGRect(x: 200, y: 200, width: 600, height: 600), role: "AXButton")
        let tooFar = QuartzActionExecutor.AXSnapCandidate(rect: CGRect(x: 550, y: 550, width: 24, height: 24), role: "AXButton")
        let nonInteractive = QuartzActionExecutor.AXSnapCandidate(rect: CGRect(x: 495, y: 495, width: 10, height: 10), role: "AXGroup")

        let snapped = QuartzActionExecutor.selectSnapTarget(
            origin: origin,
            candidates: [hugeContainer, nonInteractive, fartherLink, nearbyBtn],
            maxDistance: 28
        )
        #expect(snapped == CGPoint(x: 508, y: 520))

        #expect(QuartzActionExecutor.selectSnapTarget(origin: origin, candidates: [tooFar, hugeContainer, nonInteractive], maxDistance: 28) == nil)
        #expect(AccessibilityContextCollector.shortRoleName(for: "AXButton") == "button")
        #expect(AccessibilityContextCollector.shortRoleName(for: "AXLink") == "link")
        #expect(AccessibilityContextCollector.shortRoleName(for: "AXTextField") == "input")
        #expect(AccessibilityContextCollector.shortRoleName(for: "AXGroup") == nil)
    }
}
