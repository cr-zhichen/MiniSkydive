import AppKit
import CoreGraphics
import Foundation

/// Callbacks delivered on the main queue from `SkydiveSessionClient`.
public protocol SkydiveSessionDelegate: AnyObject {
    func sessionDidChangeConnection(_ status: ConnectionStatus, detail: String?)
    func sessionDidUpdatePhase(_ phase: AgentPhase, label: String, detail: String?)
    func sessionDidChangeLiveState(_ on: Bool, provider: String?)
    func sessionDidUpdateVoiceActivity(speaking: Bool)
    func sessionDidReceiveTranscript(_ text: String, final: Bool)
    func sessionDidReceiveReply(_ text: String)
    func sessionDidReceiveInk(_ instruction: InkDrawInstruction)
    func sessionDidUpdateTask(_ task: TaskRecord)
    func sessionDidExecuteClick(atDisplayPoint point: CGPoint)
    func sessionDidMoveVirtualCursor(atDisplayPoint point: CGPoint, verb: String)
    func sessionDidChangeTargetDisplay(_ displayId: CGDirectDisplayID)
    func sessionDidUpdateMicLevel(_ level: Float)
    func sessionDidReceiveError(code: String, message: String)
}

public extension SkydiveSessionDelegate {
    func sessionDidMoveVirtualCursor(atDisplayPoint point: CGPoint, verb: String) {}
    func sessionDidChangeTargetDisplay(_ displayId: CGDirectDisplayID) {}
}

/// Clean-room WebSocket + HTTP client connecting MiniSkydive macOS UI, ScreenCaptureEngine,
/// MicCaptureEngine, and QuartzActionExecutor to the Python `skydive-agent` backend.
public final class SkydiveSessionClient: NSObject, URLSessionWebSocketDelegate {
    public weak var delegate: SkydiveSessionDelegate?

    public let screenCapture = ScreenCaptureEngine()
    public let micCapture = MicCaptureEngine()
    public let executor = QuartzActionExecutor()
    private let axCollector = AccessibilityContextCollector()
    private let axQueue = DispatchQueue(label: "ai.miniskydive.axcollect", qos: .utility)

    private var urlSession: URLSession!
    private var webSocket: URLSessionWebSocketTask?
    private var wsURL: URL
    private var driveMode: Bool = true
    private var wantLive: Bool = true
    private var includeOwnWindows: Bool = false
    private var isStopped: Bool = true
    private var reconnectAttempt: Int = 0
    private var reconnectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var sessionId: String = ""
    private var sessionStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var audioSeq: UInt32 = 0
    private var lastLevelReportTime: CFAbsoluteTime = 0

    public init(wsURL: URL = URL(string: MiniSkydiveConstants.defaultBrainWSURL)!) {
        self.wsURL = wsURL
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        wireMediaCallbacks()
    }

    public func updateEndpoint(_ url: URL) {
        wsURL = url
    }

    public func setDriveMode(_ enabled: Bool) {
        driveMode = enabled
    }

    public func setNonIntrusiveCursorMode(_ enabled: Bool) {
        executor.nonIntrusiveCursorMode = enabled
    }

    public func setIncludeOwnWindows(_ include: Bool) {
        guard includeOwnWindows != include else { return }
        includeOwnWindows = include
        if !isStopped {
            Task { await screenCapture.start(includeOwnWindows: include) }
        }
    }

    public func connect(liveOn: Bool, driveMode: Bool, includeOwnWindows: Bool) {
        self.wantLive = liveOn
        self.driveMode = driveMode
        self.includeOwnWindows = includeOwnWindows
        self.isStopped = false
        self.reconnectAttempt = 0
        executor.startMonitoringPhysicalMouse()
        openSocket()
    }

    public func disconnect() {
        isStopped = true
        executor.stopMonitoringPhysicalMouse()
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        micCapture.stop()
        Task { await screenCapture.stop() }
        notifyMain { $0.sessionDidChangeConnection(.offline, detail: nil) }
    }

    public func setLive(_ enabled: Bool) {
        wantLive = enabled
        micCapture.isMuted = !enabled
        if enabled && !isStopped {
            micCapture.start()
            sendJSON(type: "live.start", data: [:])
        } else {
            sendJSON(type: "live.stop", data: [:])
        }
    }

    public func sendText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sendJSON(type: "input.text.append", data: ["text": trimmed])
    }

    public func sendStop(scope: String = "user") {
        sendJSON(type: "computer.input.nack", data: ["scope": scope])
    }

    public func sendTaskAction(_ type: String, taskId: String) {
        sendJSON(type: type, data: ["task_id": taskId])
    }

    // MARK: - HTTP Runtime Config (/v1/config)

    public static func httpBaseURL(from wsURL: URL) -> URL {
        var comps = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        comps.scheme = (comps.scheme == "wss") ? "https" : "http"
        comps.path = ""
        comps.query = nil
        return comps.url ?? URL(string: MiniSkydiveConstants.defaultBrainHTTPURL)!
    }

    public static func parseRuntimeConfig(from obj: [String: Any]) -> BackendRuntimeConfig {
        let llm = obj["llm"] as? [String: Any] ?? [:]
        let asr = obj["asr"] as? [String: Any] ?? [:]
        let vad = obj["vad"] as? [String: Any] ?? [:]
        let agent = obj["agent"] as? [String: Any] ?? [:]
        let ctx = obj["context"] as? [String: Any] ?? [:]
        let cap = obj["capture"] as? [String: Any] ?? [:]

        func dbl(_ d: [String: Any], _ key: String, _ fallback: Double) -> Double {
            (d[key] as? NSNumber)?.doubleValue ?? fallback
        }
        func intVal(_ d: [String: Any], _ key: String, _ fallback: Int) -> Int {
            (d[key] as? NSNumber)?.intValue ?? fallback
        }
        func boolVal(_ d: [String: Any], _ key: String, _ fallback: Bool) -> Bool {
            (d[key] as? Bool) ?? fallback
        }

        return BackendRuntimeConfig(
            llmDialect: (llm["dialect"] as? String) ?? "deepseek",
            llmBaseURL: (llm["base_url"] as? String) ?? (obj["url"] as? String) ?? "",
            llmModel: (llm["model"] as? String) ?? (obj["model"] as? String) ?? "",
            llmHasToken: (llm["has_api_key"] as? Bool) ?? (obj["has_token"] as? Bool) ?? false,
            llmTimeoutS: dbl(llm, "timeout_s", 60.0),
            llmActionMaxTokens: intVal(llm, "action_max_tokens", 768),
            llmActionReasoningEffort: (llm["action_reasoning_effort"] as? String) ?? "none",
            llmActionThinkingBudget: intVal(llm, "action_thinking_budget", 0),
            llmReflectMaxTokens: intVal(llm, "reflect_max_tokens", 6144),
            llmReflectReasoningEffort: (llm["reflect_reasoning_effort"] as? String) ?? "low",
            llmReflectThinkingBudget: intVal(llm, "reflect_thinking_budget", 0),
            llmFallbackBaseURL: (llm["fallback_base_url"] as? String) ?? "",
            llmFallbackModel: (llm["fallback_model"] as? String) ?? "",
            llmHasFallbackToken: boolVal(llm, "has_fallback_api_key", false),
            asrMode: (asr["mode"] as? String) ?? "local",
            asrEndpoint: (asr["endpoint"] as? String) ?? "https://api.siliconflow.cn/v1/audio/transcriptions",
            asrModel: (asr["model"] as? String) ?? "FunAudioLLM/SenseVoiceSmall",
            asrHasToken: (asr["has_api_key"] as? Bool) ?? (obj["asr_has_token"] as? Bool) ?? false,
            asrLanguage: (asr["language"] as? String) ?? "",
            asrTimeoutS: dbl(asr, "timeout_s", 15.0),
            asrVolcEndpoint: (asr["volc_endpoint"] as? String) ?? "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
            asrVolcResourceId: (asr["volc_resource_id"] as? String) ?? "volc.seedasr.sauc.duration",
            asrHasVolcApiKey: boolVal(asr, "has_volc_api_key", false),
            asrVolcEndWindowSizeMs: intVal(asr, "volc_end_window_size_ms", 700),
            asrVolcForceToSpeechMs: intVal(asr, "volc_force_to_speech_ms", 1000),
            asrVolcEnableNonstream: boolVal(asr, "volc_enable_nonstream", true),
            asrVolcIdleDisconnectS: dbl(asr, "volc_idle_disconnect_s", 4.0),
            vadBackend: (vad["backend"] as? String) ?? "silero",
            vadSileroThreshold: dbl(vad, "silero_threshold", 0.50),
            vadSpeechDbfs: dbl(vad, "speech_dbfs", -50.0),
            vadStartMs: intVal(vad, "start_ms", 90),
            vadHangoverMs: intVal(vad, "hangover_ms", 300),
            vadStreamingPartial: boolVal(vad, "streaming_partial", true),
            vadPartialMinMs: intVal(vad, "partial_min_ms", 300),
            vadPartialIntervalMs: intVal(vad, "partial_interval_ms", 250),
            virtualCursor: boolVal(agent, "virtual_cursor", boolVal(obj, "virtual_cursor", true)),
            captureMaxEdge: intVal(cap, "max_edge", intVal(agent, "watch_max_edge", 1280)),
            captureJpegQuality: intVal(cap, "jpeg_quality", intVal(agent, "jpeg_quality", 60)),
            agentCoordSpace: (agent["coord_space"] as? String) ?? "pixel",
            agentReflectMode: (agent["reflect_mode"] as? String) ?? "always",
            agentMaxStepsPerTask: intVal(agent, "max_steps_per_task", 36),
            agentFastBurstMaxSteps: intVal(agent, "fast_burst_max_steps", 12),
            agentPostActionSettleMs: intVal(agent, "post_action_settle_ms", 180),
            agentAutoCaptureScreen: boolVal(agent, "auto_capture_screen", true),
            agentProactiveScreenWatch: boolVal(agent, "proactive_screen_watch", true),
            agentWatchMinIntervalS: dbl(agent, "watch_min_interval_s", 0.6),
            agentWatchMinChangeRatio: dbl(agent, "watch_min_change_ratio", 0.03),
            agentWatchPostActionCooldownS: dbl(agent, "watch_post_action_cooldown_s", 0.8),
            agentActiveStreamMinIntervalS: dbl(agent, "active_stream_min_interval_s", 0.12),
            agentActiveStreamMinChangeRatio: dbl(agent, "active_stream_min_change_ratio", 0.012),
            agentThinkFrameIntervalMs: intVal(agent, "think_frame_interval_ms", 220),
            agentEarlyActionOnPartial: boolVal(agent, "early_action_on_partial", true),
            agentEarlyActionMinChars: intVal(agent, "early_action_min_chars", 3),
            agentEarlyActionMaxPerUtterance: intVal(agent, "early_action_max_per_utterance", 5),
            agentAllowSlowBash: boolVal(agent, "allow_slow_bash", true),
            agentSlowBashTimeoutS: dbl(agent, "slow_bash_timeout_s", 30.0),
            agentSlowMaxToolRounds: intVal(agent, "slow_max_tool_rounds", 12),
            contextMaxTokens: intVal(ctx, "max_tokens", 131072),
            contextReserveOutputTokens: intVal(ctx, "reserve_output_tokens", 4096),
            contextEvictHighRatio: dbl(ctx, "evict_high_ratio", 0.90),
            contextRolloverIdleRatio: dbl(ctx, "rollover_idle_ratio", 0.85),
            contextEvictTargetRatio: dbl(ctx, "evict_target_ratio", 0.50),
            contextCompactEvictedSummary: boolVal(ctx, "compact_evicted_summary", true),
            contextPrefillOnRollover: boolVal(ctx, "prefill_on_rollover", true),
            contextPersistentDesktopMemory: boolVal(ctx, "persistent_desktop_memory", true),
            contextRestoreRecentMemory: boolVal(ctx, "restore_recent_memory", true),
            contextRunsDir: (ctx["runs_dir"] as? String) ?? ""
        )
    }

    public static func fetchRuntimeConfig(wsURL: URL) async -> BackendRuntimeConfig? {
        let url = httpBaseURL(from: wsURL).appendingPathComponent("v1/config")
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return parseRuntimeConfig(from: obj)
        } catch {
            return nil
        }
    }

    public static func postRuntimeConfig(
        wsURL: URL,
        config: BackendRuntimeConfig,
        llmToken: String? = nil,
        clearLLMToken: Bool = false,
        fallbackLLMToken: String? = nil,
        clearFallbackLLMToken: Bool = false,
        asrToken: String? = nil,
        clearASRToken: Bool = false,
        volcASRApiKey: String? = nil,
        clearVolcASRApiKey: Bool = false
    ) async -> Result<BackendRuntimeConfig, Error> {
        let url = httpBaseURL(from: wsURL).appendingPathComponent("v1/config")

        var llmPayload: [String: Any] = [
            "dialect": config.llmDialect.trimmingCharacters(in: .whitespacesAndNewlines),
            "base_url": config.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            "model": config.llmModel.trimmingCharacters(in: .whitespacesAndNewlines),
            "timeout_s": config.llmTimeoutS,
            "action_max_tokens": config.llmActionMaxTokens,
            "action_reasoning_effort": config.llmActionReasoningEffort,
            "action_thinking_budget": config.llmActionThinkingBudget,
            "reflect_max_tokens": config.llmReflectMaxTokens,
            "reflect_reasoning_effort": config.llmReflectReasoningEffort,
            "reflect_thinking_budget": config.llmReflectThinkingBudget,
            "fallback_base_url": config.llmFallbackBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            "fallback_model": config.llmFallbackModel.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        if clearLLMToken {
            llmPayload["api_key"] = ""
        } else if let tok = llmToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
            llmPayload["api_key"] = tok
        }
        if clearFallbackLLMToken {
            llmPayload["fallback_api_key"] = ""
        } else if let ftok = fallbackLLMToken?.trimmingCharacters(in: .whitespacesAndNewlines), !ftok.isEmpty {
            llmPayload["fallback_api_key"] = ftok
        }

        var asrPayload: [String: Any] = [
            "mode": config.asrMode,
            "endpoint": config.asrEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            "model": config.asrModel.trimmingCharacters(in: .whitespacesAndNewlines),
            "language": config.asrLanguage.trimmingCharacters(in: .whitespacesAndNewlines),
            "timeout_s": config.asrTimeoutS,
            "volc_endpoint": config.asrVolcEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            "volc_resource_id": config.asrVolcResourceId.trimmingCharacters(in: .whitespacesAndNewlines),
            "volc_end_window_size_ms": config.asrVolcEndWindowSizeMs,
            "volc_force_to_speech_ms": config.asrVolcForceToSpeechMs,
            "volc_enable_nonstream": config.asrVolcEnableNonstream,
            "volc_idle_disconnect_s": config.asrVolcIdleDisconnectS,
        ]
        if clearASRToken {
            asrPayload["api_key"] = ""
        } else if let atok = asrToken?.trimmingCharacters(in: .whitespacesAndNewlines), !atok.isEmpty {
            asrPayload["api_key"] = atok
        }
        if clearVolcASRApiKey {
            asrPayload["volc_api_key"] = ""
        } else if let vkey = volcASRApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !vkey.isEmpty {
            asrPayload["volc_api_key"] = vkey
        }

        let vadPayload: [String: Any] = [
            "backend": config.vadBackend,
            "silero_threshold": config.vadSileroThreshold,
            "speech_dbfs": config.vadSpeechDbfs,
            "start_ms": config.vadStartMs,
            "hangover_ms": config.vadHangoverMs,
            "streaming_partial": config.vadStreamingPartial,
            "partial_min_ms": config.vadPartialMinMs,
            "partial_interval_ms": config.vadPartialIntervalMs,
        ]

        let agentPayload: [String: Any] = [
            "virtual_cursor": config.virtualCursor,
            "watch_max_edge": config.captureMaxEdge,
            "jpeg_quality": config.captureJpegQuality,
            "coord_space": config.agentCoordSpace,
            "reflect_mode": config.agentReflectMode,
            "max_steps_per_task": config.agentMaxStepsPerTask,
            "fast_burst_max_steps": config.agentFastBurstMaxSteps,
            "post_action_settle_ms": config.agentPostActionSettleMs,
            "auto_capture_screen": config.agentAutoCaptureScreen,
            "proactive_screen_watch": config.agentProactiveScreenWatch,
            "watch_min_interval_s": config.agentWatchMinIntervalS,
            "watch_min_change_ratio": config.agentWatchMinChangeRatio,
            "watch_post_action_cooldown_s": config.agentWatchPostActionCooldownS,
            "active_stream_min_interval_s": config.agentActiveStreamMinIntervalS,
            "active_stream_min_change_ratio": config.agentActiveStreamMinChangeRatio,
            "think_frame_interval_ms": config.agentThinkFrameIntervalMs,
            "early_action_on_partial": config.agentEarlyActionOnPartial,
            "early_action_min_chars": config.agentEarlyActionMinChars,
            "early_action_max_per_utterance": config.agentEarlyActionMaxPerUtterance,
            "allow_slow_bash": config.agentAllowSlowBash,
            "slow_bash_timeout_s": config.agentSlowBashTimeoutS,
            "slow_max_tool_rounds": config.agentSlowMaxToolRounds,
        ]

        var contextPayload: [String: Any] = [
            "max_tokens": config.contextMaxTokens,
            "reserve_output_tokens": config.contextReserveOutputTokens,
            "evict_high_ratio": config.contextEvictHighRatio,
            "rollover_idle_ratio": config.contextRolloverIdleRatio,
            "evict_target_ratio": config.contextEvictTargetRatio,
            "compact_evicted_summary": config.contextCompactEvictedSummary,
            "prefill_on_rollover": config.contextPrefillOnRollover,
            "persistent_desktop_memory": config.contextPersistentDesktopMemory,
            "restore_recent_memory": config.contextRestoreRecentMemory,
        ]
        let runsDirTrimmed = config.contextRunsDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !runsDirTrimmed.isEmpty {
            contextPayload["runs_dir"] = runsDirTrimmed
        }

        let payload: [String: Any] = [
            "llm": llmPayload,
            "asr": asrPayload,
            "vad": vadPayload,
            "agent": agentPayload,
            "context": contextPayload,
            "capture": [
                "max_edge": config.captureMaxEdge,
                "jpeg_quality": config.captureJpegQuality,
            ],
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 6.0
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP error"
                return .failure(NSError(domain: "MiniSkydive", code: 10, userInfo: [NSLocalizedDescriptionKey: msg]))
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return .success(parseRuntimeConfig(from: obj))
            }
            if let fetched = await fetchRuntimeConfig(wsURL: wsURL) {
                return .success(fetched)
            }
            return .success(config)
        } catch {
            return .failure(error)
        }
    }

    public static func clearHistory(wsURL: URL) async -> Result<Int, Error> {
        let url = httpBaseURL(from: wsURL).appendingPathComponent("v1/history/clear")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP error"
                return .failure(NSError(domain: "MiniSkydive", code: 11, userInfo: [NSLocalizedDescriptionKey: msg]))
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let removed = (obj?["removed_entries"] as? NSNumber)?.intValue ?? 0
            return .success(removed)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Internal Socket Management

    private func openSocket() {
        guard !isStopped else { return }
        receiveTask?.cancel()
        webSocket?.cancel(with: .goingAway, reason: nil)

        notifyMain { $0.sessionDidChangeConnection(.connecting, detail: "Connecting to \(self.wsURL.host ?? "127.0.0.1")") }

        sessionStartTime = CFAbsoluteTimeGetCurrent()
        audioSeq = 0
        let task = urlSession.webSocketTask(with: wsURL)
        task.maximumMessageSize = 32 * 1024 * 1024
        self.webSocket = task
        task.resume()
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        guard webSocketTask === self.webSocket else { return }
        reconnectAttempt = 0
        sendHandshake()
        startReceiving(on: webSocketTask)
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        guard webSocketTask === self.webSocket else { return }
        scheduleReconnect(reason: "Connection closed")
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.webSocket else { return }
        if let error, !isStopped {
            scheduleReconnect(reason: error.localizedDescription)
        }
    }

    private func sendHandshake() {
        let displays = screenCapture.currentDisplays().map { d -> [String: Any] in
            ["id": d.id, "width": d.width, "height": d.height, "scale": d.scale]
        }
        sendJSON(type: "session.create", data: [
            "client": MiniSkydiveConstants.clientName,
            "mode": driveMode ? "drive" : "dry-run",
            "modes": ["drive", "dry-run"],
            "displays": displays,
            "capabilities": ["fresh_frame", "virtual_cursor"],
        ])
    }

    private func startReceiving(on task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isStopped {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        self.handleIncomingJSON(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8), text.first == "{" {
                            self.handleIncomingJSON(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    if !self.isStopped && !Task.isCancelled {
                        self.scheduleReconnect(reason: error.localizedDescription)
                    }
                    break
                }
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard !isStopped else { return }
        webSocket = nil
        receiveTask?.cancel()
        micCapture.stop()
        Task { await screenCapture.stop() }

        reconnectAttempt += 1
        let delay = min(6.0, pow(1.5, Double(min(reconnectAttempt, 5))) * 0.5)
        notifyMain { $0.sessionDidChangeConnection(.unreachable, detail: reason) }

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.openSocket()
        }
    }

    private func wireMediaCallbacks() {
        screenCapture.onFrame = { [weak self] jpegData, meta in
            guard let self, !self.isStopped else { return }
            let ts = max(0, CFAbsoluteTimeGetCurrent() - self.sessionStartTime)
            let packet = MediaPacketCodec.encode(
                channel: .jpegFrame,
                timestamp: ts,
                sequence: meta.sequence,
                payload: jpegData
            )
            self.sendBinary(packet)
            let dispId = CGDirectDisplayID(meta.displayId)
            self.axQueue.async { [weak self] in
                guard let self, !self.isStopped else { return }
                var metaPayload: [String: Any] = [
                    "seq": Int(meta.sequence),
                    "display": meta.displayId,
                    "width": meta.width,
                    "height": meta.height,
                    "changed_rect": meta.changedRect,
                    "change_ratio": meta.changeRatio,
                ]
                if let snap = self.axCollector.collectSnapshot(displayId: dispId, minIntervalSeconds: 0.5),
                   !snap.elements.isEmpty {
                    metaPayload["frontmost_app"] = snap.appName
                    metaPayload["ax_elements"] = snap.elements.map { $0.toWireDict() }
                }
                self.sendJSON(type: "media.frame.meta", data: metaPayload)
            }
        }

        micCapture.onPCMChunk = { [weak self] pcmData, level in
            guard let self, !self.isStopped else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if (now - self.lastLevelReportTime) >= 0.05 {
                self.lastLevelReportTime = now
                self.notifyMain { $0.sessionDidUpdateMicLevel(level) }
            }
            guard !pcmData.isEmpty else { return }
            self.audioSeq &+= 1
            let ts = max(0, now - self.sessionStartTime)
            let packet = MediaPacketCodec.encode(
                channel: .pcm24kMono,
                timestamp: ts,
                sequence: self.audioSeq,
                payload: pcmData
            )
            self.sendBinary(packet)
        }

        micCapture.onError = { [weak self] msg in
            self?.notifyMain { $0.sessionDidReceiveError(code: "mic", message: msg) }
        }

        screenCapture.onError = { [weak self] msg in
            guard let self else { return }
            NSLog("MiniSkydive ScreenCaptureKit warning (%@)", msg)
            if self.screenCapture.permissionDenied {
                self.notifyMain { $0.sessionDidReceiveError(code: "screen", message: msg) }
            }
        }

        screenCapture.onActiveDisplayChanged = { [weak self] displayId in
            self?.notifyMain { $0.sessionDidChangeTargetDisplay(displayId) }
        }
    }

    public func retryScreenCaptureIfNeeded() async {
        guard !isStopped, !screenCapture.isCapturing else { return }
        await screenCapture.start(includeOwnWindows: includeOwnWindows)
    }

    // MARK: - Protocol Encoding & Decoding

    private func sendBinary(_ data: Data, completion: (() -> Void)? = nil) {
        webSocket?.send(.data(data)) { _ in completion?() }
    }

    private func sendJSON(type: String, data: [String: Any]) {
        guard let ws = webSocket else { return }
        let envelope: [String: Any] = [
            "type": type,
            "id": "cli_\(UUID().uuidString.prefix(12))",
            "session": sessionId,
            "ts": max(0, CFAbsoluteTimeGetCurrent() - sessionStartTime),
            "data": data,
        ]
        guard let encoded = try? JSONSerialization.data(withJSONObject: envelope),
              let text = String(data: encoded, encoding: .utf8) else {
            return
        }
        ws.send(.string(text)) { _ in }
    }

    public static func parseInkInstruction(from data: [String: Any]) -> InkDrawInstruction? {
        guard let shape = data["shape"] as? String else { return nil }
        let params = data["params"] as? [String: Any] ?? [:]

        func parsePoints(_ raw: Any?) -> [[Double]] {
            guard let arr = raw as? [[Any]] else { return [] }
            return arr.compactMap { pair -> [Double]? in
                guard pair.count >= 2,
                      let x = toDouble(pair[0]),
                      let y = toDouble(pair[1]) else { return nil }
                return [x, y]
            }
        }

        return InkDrawInstruction(
            shape: shape.lowercased(),
            color: data["color"] as? String,
            ttlMs: (data["ttl_ms"] as? NSNumber)?.intValue,
            text: params["text"] as? String,
            points: parsePoints(params["points"]),
            normPoints: parsePoints(params["norm_points"]),
            frameWidth: toDouble(params["frame_w"]) ?? 0,
            frameHeight: toDouble(params["frame_h"]) ?? 0,
            width: toDouble(params["width"]),
            x: toDouble(params["x"]),
            y: toDouble(params["y"]),
            nx: toDouble(params["nx"]),
            ny: toDouble(params["ny"]),
            bg: (params["bg"] as? Bool) ?? true
        )
    }

    private static func toDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private func handleIncomingJSON(_ rawText: String) {
        guard let data = rawText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        let d = obj["data"] as? [String: Any] ?? [:]

        switch type {
        case "session.created":
            sessionId = (d["session"] as? String) ?? ""
            notifyMain { $0.sessionDidChangeConnection(.connected, detail: d["provider"] as? String) }
            Task { await screenCapture.start(includeOwnWindows: includeOwnWindows) }
            if wantLive {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isStopped, self.wantLive else { return }
                    self.micCapture.isMuted = false
                    self.micCapture.start()
                    self.sendJSON(type: "live.start", data: [:])
                }
            }

        case "computer.label.updated":
            let label = (d["label"] as? String) ?? "Idle"
            let detail = d["detail"] as? String
            let phase: AgentPhase = {
                switch label.lowercased() {
                case "listening": return .listening
                case "working", "thinking", "acting": return .working
                case "paused": return .paused
                case "error": return .error
                default: return .idle
                }
            }()
            notifyMain { $0.sessionDidUpdatePhase(phase, label: label, detail: detail) }

        case "live.state":
            let on = (d["on"] as? Bool) ?? false
            wantLive = on
            micCapture.isMuted = !on
            if on { micCapture.start() }
            notifyMain { $0.sessionDidChangeLiveState(on, provider: d["provider"] as? String) }

        case "live.activity":
            let speaking = (d["active"] as? Bool) ?? false
            if speaking {
                Task { [weak self] in
                    await self?.screenCapture.switchToCursorDisplayIfNeeded()
                }
            }
            notifyMain { $0.sessionDidUpdateVoiceActivity(speaking: speaking) }

        case "live.transcript":
            let text = (d["text"] as? String) ?? ""
            let isFinal = (d["final"] as? Bool) ?? true
            if !text.isEmpty {
                notifyMain { $0.sessionDidReceiveTranscript(text, final: isFinal) }
            }

        case "say":
            let text = (d["text"] as? String) ?? ""
            if !text.isEmpty {
                notifyMain { $0.sessionDidReceiveReply(text) }
            }

        case "ink.draw":
            if let instruction = Self.parseInkInstruction(from: d) {
                notifyMain { $0.sessionDidReceiveInk(instruction) }
            }

        case "cursor.move":
            if let nx = (d["nx"] as? NSNumber)?.doubleValue,
               let ny = (d["ny"] as? NSNumber)?.doubleValue {
                let dispId = (d["display"] as? NSNumber).map { CGDirectDisplayID($0.intValue) } ?? screenCapture.activeDisplayId
                let bounds = CGDisplayBounds(dispId)
                let pt = CGPoint(
                    x: bounds.origin.x + CGFloat(min(max(0.0, nx), 1.0)) * bounds.width,
                    y: bounds.origin.y + CGFloat(min(max(0.0, ny), 1.0)) * bounds.height
                )
                let verb = (d["verb"] as? String) ?? "move"
                notifyMain {
                    $0.sessionDidChangeTargetDisplay(dispId)
                    $0.sessionDidMoveVirtualCursor(atDisplayPoint: pt, verb: verb)
                }
            }

        case "task.updated":
            guard let tid = d["task_id"] as? String else { return }
            let record = TaskRecord(
                id: tid,
                title: (d["title"] as? String) ?? "Task",
                state: (d["state"] as? String) ?? "active",
                notes: (d["notes"] as? [String]) ?? []
            )
            notifyMain { $0.sessionDidUpdateTask(record) }

        case "media.frame.request":
            let requestId = (d["request_id"] as? String) ?? ""
            Task { [weak self] in
                guard let self else { return }
                guard let (data, meta) = await self.screenCapture.captureFreshFrame() else {
                    self.sendJSON(type: "media.frame.result", data: ["request_id": requestId, "ok": false])
                    return
                }
                let ts = max(0, CFAbsoluteTimeGetCurrent() - self.sessionStartTime)
                let packet = MediaPacketCodec.encode(
                    channel: .jpegFrame,
                    timestamp: ts,
                    sequence: meta.sequence,
                    payload: data
                )
                let dispId = CGDirectDisplayID(meta.displayId)
                let snap = await withCheckedContinuation { (cont: CheckedContinuation<AXWindowSnapshot?, Never>) in
                    self.axQueue.async { [weak self] in
                        cont.resume(returning: self?.axCollector.collectSnapshot(displayId: dispId, minIntervalSeconds: 0))
                    }
                }
                self.sendBinary(packet) { [weak self] in
                    var resPayload: [String: Any] = [
                        "request_id": requestId,
                        "ok": true,
                        "seq": Int(meta.sequence),
                    ]
                    if let snap, !snap.elements.isEmpty {
                        resPayload["frontmost_app"] = snap.appName
                        resPayload["ax_elements"] = snap.elements.map { $0.toWireDict() }
                    }
                    self?.sendJSON(type: "media.frame.result", data: resPayload)
                }
            }

        case "computer.commands":
            let cmdsRaw = d["cmds"] as? [[String: Any]] ?? []
            let cmds: [IncomingCommand] = cmdsRaw.compactMap { item in
                guard let cmdId = item["cmd_id"] as? String,
                      let line = item["line"] as? String else { return nil }
                let seq = UInt32((item["frame_seq"] as? NSNumber)?.intValue ?? 0)
                let mode = (item["mode"] as? String) ?? (driveMode ? "drive" : "dry-run")
                let target = item["target"] as? [String: Any]
                let disp = (target?["display"] as? NSNumber)?.intValue
                return IncomingCommand(cmdId: cmdId, line: line, frameSeq: seq, mode: mode, displayId: disp)
            }
            guard !cmds.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                var results: [[String: Any]] = []
                for cmd in cmds {
                    let frameSz = self.screenCapture.latestFrameSize
                    let dispId = self.screenCapture.activeDisplayId
                    let targetDisplay = cmd.displayId.map { CGDirectDisplayID($0) } ?? dispId
                    if let parsed = QuartzActionExecutor.parse(line: cmd.line) {
                        let bounds = CGDisplayBounds(targetDisplay)
                        let pointerInfo: (pt: CGPoint, isClick: Bool, verb: String)? = {
                            switch parsed {
                            case .move(let x, let y):
                                return (QuartzActionExecutor.mapToDisplayPoint(x: x, y: y, frameSize: frameSz, displayBounds: bounds), false, "move")
                            case .click(let x, let y, _, _):
                                return (QuartzActionExecutor.mapToDisplayPoint(x: x, y: y, frameSize: frameSz, displayBounds: bounds), true, "click")
                            case .drag(let x1, let y1, _, _):
                                return (QuartzActionExecutor.mapToDisplayPoint(x: x1, y: y1, frameSize: frameSz, displayBounds: bounds), true, "drag")
                            case .scroll(let x, let y, _, _):
                                return (QuartzActionExecutor.mapToDisplayPoint(x: x, y: y, frameSize: frameSz, displayBounds: bounds), false, "scroll")
                            default:
                                return nil
                            }
                        }()
                        if let info = pointerInfo {
                            self.notifyMain {
                                $0.sessionDidChangeTargetDisplay(targetDisplay)
                                $0.sessionDidMoveVirtualCursor(atDisplayPoint: info.pt, verb: info.verb)
                                if info.isClick {
                                    $0.sessionDidExecuteClick(atDisplayPoint: info.pt)
                                }
                            }
                        }
                    }
                    let outcome = await self.executor.execute(
                        command: cmd,
                        frameSize: frameSz,
                        displayId: dispId
                    )
                    var entry: [String: Any] = ["cmd_id": outcome.cmdId, "ok": outcome.ok]
                    if let err = outcome.error { entry["error"] = err }
                    results.append(entry)
                }
                self.sendJSON(type: "computer.command.results", data: ["results": results])
            }

        case "error":
            let code = (d["code"] as? String) ?? "runtime"
            let message = (d["message"] as? String) ?? "Unknown error"
            notifyMain { $0.sessionDidReceiveError(code: code, message: message) }

        default:
            break
        }
    }

    private func notifyMain(_ block: @escaping (SkydiveSessionDelegate) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let delegate = self?.delegate else { return }
            block(delegate)
        }
    }
}
