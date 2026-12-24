import AppKit
import MiniSkydiveKit
import SwiftUI

private struct VisionProviderPreset: Identifiable {
    let id: String
    let name: String
    let dialect: String
    let baseURL: String
    let model: String

    static let all: [VisionProviderPreset] = [
        VisionProviderPreset(id: "openai", name: "OpenAI", dialect: "deepseek", baseURL: "https://api.openai.com/v1", model: "gpt-4o"),
        VisionProviderPreset(id: "deepseek", name: "DeepSeek", dialect: "deepseek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        VisionProviderPreset(id: "openrouter", name: "OpenRouter", dialect: "deepseek", baseURL: "https://openrouter.ai/api/v1", model: "google/gemini-2.5-flash"),
        VisionProviderPreset(id: "siliconflow", name: "SiliconFlow", dialect: "deepseek", baseURL: "https://api.siliconflow.cn/v1", model: "Qwen/Qwen2.5-VL-72B-Instruct"),
        VisionProviderPreset(id: "dashscope", name: "DashScope", dialect: "deepseek", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-vl-max"),
        VisionProviderPreset(id: "gemini_http", name: "Gemini (OpenAI Compatible)", dialect: "deepseek", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash"),
        VisionProviderPreset(id: "openai_rt", name: "OpenAI Realtime", dialect: "openai_realtime", baseURL: "", model: "gpt-4o-realtime-preview"),
        VisionProviderPreset(id: "gemini_live", name: "Gemini Live", dialect: "gemini_live", baseURL: "", model: "gemini-2.5-flash-native-audio-preview"),
        VisionProviderPreset(id: "ollama", name: "Ollama (Local)", dialect: "deepseek", baseURL: "http://127.0.0.1:11434/v1", model: "qwen2.5vl:7b"),
        VisionProviderPreset(id: "vllm", name: "vLLM (Local)", dialect: "deepseek", baseURL: "http://127.0.0.1:8000/v1", model: "your-vision-model"),
    ]
}

struct SettingsWindowView: View {
    @ObservedObject var vm: MiniSkydiveViewModel

    enum SectionTab: String, CaseIterable, Identifiable {
        case api = "API & Model"
        case speech = "Speech & Audio"
        case vision = "Vision & Agent"
        case memory = "Memory & History"
        case general = "General"
        case shortcuts = "Shortcuts"
        case permissions = "Permissions"

        var id: String { rawValue }
        var icon: (String, Color) {
            switch self {
            case .api: return ("key.horizontal.fill", MSDesign.sky)
            case .speech: return ("waveform", MSDesign.indigo)
            case .vision: return ("eye.fill", .purple)
            case .memory: return ("tray.full.fill", .orange)
            case .general: return ("gearshape.fill", .gray)
            case .shortcuts: return ("command", .gray)
            case .permissions: return ("lock.fill", MSDesign.emerald)
            }
        }
    }

    @State private var selectedTab: SectionTab? = .api
    @State private var showClearHistoryConfirm: Bool = false
    @State private var recordingShortcut: MiniSkydiveViewModel.ShortcutKind? = nil

    var body: some View {
        NavigationSplitView {
            List(SectionTab.allCases, selection: $selectedTab) { tab in
                Label {
                    Text(LocalizedStringKey(tab.rawValue)).font(.system(size: 13))
                } icon: {
                    Image(systemName: tab.icon.0)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(tab.icon.1.opacity(0.85)))
                }
                .tag(tab)
            }
            .navigationSplitViewColumnWidth(185)
        } detail: {
            Group {
                switch selectedTab ?? .api {
                case .api: apiTab
                case .speech: speechTab
                case .vision: visionAgentTab
                case .memory: memoryTab
                case .general: generalTab
                case .shortcuts: shortcutsTab
                case .permissions: permissionsTab
                }
            }
            .formStyle(.grouped)
            .toggleStyle(IndigoSwitchStyle())
        }
        .environment(\.locale, vm.resolvedLocale)
        .tint(MSDesign.indigo)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 500, idealHeight: 580)
        .onAppear {
            vm.refreshPermissions()
            vm.refreshMicDevices()
            Task { await vm.syncConfigFromBackend() }
        }
    }

    // MARK: - Shared Save Footer

    private var saveApplySection: some View {
        Section {
            HStack {
                if let banner = vm.configBanner {
                    Text(banner.message)
                        .foregroundStyle(banner.succeeded ? .green : .red)
                }
                Spacer()
                Button(vm.isSavingConfig ? String(localized: "Applying…") : String(localized: "Save & Apply")) {
                    vm.applyConfig()
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isSavingConfig)
            }
        }
    }

    // MARK: - 1. API & Model

    private var apiTab: some View {
        Form {
            Section("Vision Reasoning LLM & Realtime API") {
                HStack {
                    Text("Provider Preset")
                    Spacer()
                    Menu("Apply Preset") {
                        ForEach(VisionProviderPreset.all) { preset in
                            Button(preset.name) {
                                vm.llmDialect = preset.dialect
                                vm.llmBaseURL = preset.baseURL
                                vm.llmModel = preset.model
                            }
                        }
                    }
                    .fixedSize()
                }
                Picker("Protocol", selection: $vm.llmDialect) {
                    Text("HTTP VLM").tag("deepseek")
                    Text("OpenAI Realtime").tag("openai_realtime")
                    Text("Gemini Live").tag("gemini_live")
                }
                .pickerStyle(.segmented)
                TextField(vm.llmDialect == "deepseek" ? String(localized: "API Base URL") : String(localized: "Realtime WebSocket URL (optional)"), text: $vm.llmBaseURL)
                    .font(.system(.body, design: .monospaced))
                TextField(vm.llmDialect == "deepseek" ? String(localized: "Vision Model") : String(localized: "Realtime Model ID"), text: $vm.llmModel)
                    .font(.system(.body, design: .monospaced))
                HStack {
                    SecureField(
                        vm.hasSavedLLMToken ? String(localized: "Saved (enter to replace)") : String(localized: "API Key (sk-...)"),
                        text: $vm.llmTokenInput
                    )
                    .font(.system(.body, design: .monospaced))
                    if vm.hasSavedLLMToken {
                        Button("Clear") { vm.applyConfig(clearLLMToken: true) }
                    }
                }
            }

            Section("Thinking & Output Controls") {
                Picker("Fast Action Thinking", selection: $vm.backendConfig.llmActionReasoningEffort) {
                    Text("Off").tag("none")
                    Text("Model Default").tag("default")
                    Text("Minimal").tag("minimal")
                    Text("Low").tag("low")
                    Text("Medium").tag("medium")
                    Text("High").tag("high")
                    Text("Extra High").tag("xhigh")
                }

                if vm.backendConfig.llmActionReasoningEffort != "none" {
                    Stepper(value: $vm.backendConfig.llmActionThinkingBudget, in: 0...32768, step: 256) {
                        HStack {
                            Text("Fast Thinking Budget")
                            Spacer()
                            Text(
                                vm.backendConfig.llmActionThinkingBudget == 0
                                    ? String(localized: "By Effort")
                                    : "\(vm.backendConfig.llmActionThinkingBudget) tok"
                            )
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                Stepper(value: $vm.backendConfig.llmActionMaxTokens, in: 128...8192, step: 128) {
                    HStack {
                        Text("Action Max Tokens")
                        Spacer()
                        Text("\(vm.backendConfig.llmActionMaxTokens)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Picker("Slow Reflection Thinking", selection: $vm.backendConfig.llmReflectReasoningEffort) {
                    Text("Off").tag("none")
                    Text("Model Default").tag("default")
                    Text("Minimal").tag("minimal")
                    Text("Low").tag("low")
                    Text("Medium").tag("medium")
                    Text("High").tag("high")
                    Text("Extra High").tag("xhigh")
                }

                if vm.backendConfig.llmReflectReasoningEffort != "none" {
                    Stepper(value: $vm.backendConfig.llmReflectThinkingBudget, in: 0...32768, step: 256) {
                        HStack {
                            Text("Slow Thinking Budget")
                            Spacer()
                            Text(
                                vm.backendConfig.llmReflectThinkingBudget == 0
                                    ? String(localized: "By Effort")
                                    : "\(vm.backendConfig.llmReflectThinkingBudget) tok"
                            )
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                Stepper(value: $vm.backendConfig.llmReflectMaxTokens, in: 512...32768, step: 512) {
                    HStack {
                        Text("Reflection Max Tokens")
                        Spacer()
                        Text("\(vm.backendConfig.llmReflectMaxTokens)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                EditableSliderRow(
                    "Request Timeout",
                    value: $vm.backendConfig.llmTimeoutS,
                    in: 10...300,
                    step: 5,
                    decimals: 0,
                    unit: "s",
                    fieldWidth: 52
                )

                Text("Automatically adapts official thinking parameters for OpenRouter, OpenAI, Gemini, DeepSeek, DashScope, SiliconFlow, and local vLLM.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Fallback Model") {
                TextField("Fallback Base URL", text: $vm.backendConfig.llmFallbackBaseURL)
                    .font(.system(.body, design: .monospaced))
                TextField("Fallback Model", text: $vm.backendConfig.llmFallbackModel)
                    .font(.system(.body, design: .monospaced))
                HStack {
                    SecureField(
                        vm.hasSavedFallbackLLMToken ? String(localized: "Saved (enter to replace)") : String(localized: "Fallback API Key"),
                        text: $vm.fallbackLLMTokenInput
                    )
                    .font(.system(.body, design: .monospaced))
                    if vm.hasSavedFallbackLLMToken {
                        Button("Clear") { vm.applyConfig(clearFallbackLLMToken: true) }
                    }
                }
                Text("Automatically used when the primary model endpoint is unreachable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            saveApplySection
        }
    }

    // MARK: - 2. Speech & Audio

    private var speechTab: some View {
        Form {
            Section("Microphone Input") {
                HStack {
                    Picker("Input Device", selection: $vm.selectedMicDeviceUID) {
                        Text("System Default").tag("")
                        ForEach(vm.availableMicDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    Button("Refresh") {
                        vm.refreshMicDevices()
                    }
                }
                Toggle("Hardware Echo Cancellation (AEC)", isOn: $vm.echoCancellationEnabled)
            }

            Section("Speech Recognition") {
                Picker("Engine", selection: $vm.asrMode) {
                    Text("Local").tag("local")
                    Text("Doubao Stream").tag("volcengine")
                    Text("Custom API").tag("http")
                }
                .pickerStyle(.segmented)

                Picker("Recognition Language", selection: $vm.backendConfig.asrLanguage) {
                    Text("Auto Detect").tag("")
                    Text("Chinese (zh)").tag("zh")
                    Text("English (en)").tag("en")
                    Text("Japanese (ja)").tag("ja")
                    Text("Korean (ko)").tag("ko")
                    Text("Cantonese (yue)").tag("yue")
                }

                if vm.asrMode == "local" {
                    Text("On-device speech recognition — works offline with no API key required.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if vm.asrMode == "volcengine" {
                    HStack {
                        SecureField(
                            vm.hasSavedVolcASRApiKey ? String(localized: "Saved (enter to replace)") : String(localized: "Volcengine API Key"),
                            text: $vm.volcASRApiKeyInput
                        )
                        .font(.system(.body, design: .monospaced))
                        if vm.hasSavedVolcASRApiKey {
                            Button("Clear") { vm.applyConfig(clearVolcASRApiKey: true) }
                        }
                    }
                    HStack {
                        TextField("Resource ID", text: $vm.backendConfig.asrVolcResourceId)
                            .font(.system(.body, design: .monospaced))
                        Menu("Preset") {
                            Button("Doubao 2.0 Duration (volc.seedasr.sauc.duration)") {
                                vm.backendConfig.asrVolcResourceId = "volc.seedasr.sauc.duration"
                            }
                            Button("Doubao 1.0 Duration (volc.bigasr.sauc.duration)") {
                                vm.backendConfig.asrVolcResourceId = "volc.bigasr.sauc.duration"
                            }
                            Button("Doubao 2.0 Concurrent (volc.seedasr.sauc.concurrent)") {
                                vm.backendConfig.asrVolcResourceId = "volc.seedasr.sauc.concurrent"
                            }
                        }
                        .fixedSize()
                    }
                    TextField("Volcengine WebSocket URL", text: $vm.backendConfig.asrVolcEndpoint)
                        .font(.system(.body, design: .monospaced))

                    Stepper(value: $vm.backendConfig.asrVolcEndWindowSizeMs, in: 200...3000, step: 100) {
                        HStack {
                            Text("Pause to Finalize")
                            Spacer()
                            Text("\(vm.backendConfig.asrVolcEndWindowSizeMs) ms")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Stepper(value: $vm.backendConfig.asrVolcForceToSpeechMs, in: 200...10000, step: 100) {
                        HStack {
                            Text("Min Utterance Before Finalize")
                            Spacer()
                            Text("\(vm.backendConfig.asrVolcForceToSpeechMs) ms")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("Two-pass nonstream refinement", isOn: $vm.backendConfig.asrVolcEnableNonstream)

                    EditableSliderRow(
                        "Idle Auto-Disconnect",
                        value: $vm.backendConfig.asrVolcIdleDisconnectS,
                        in: 1.5...15.0,
                        step: 0.5,
                        decimals: 1,
                        unit: "s",
                        fieldWidth: 52
                    )

                    Text("Local VAD opens the stream when you speak and closes it after idle silence to avoid billing during quiet periods.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField("ASR Endpoint", text: $vm.asrEndpoint)
                        .font(.system(.body, design: .monospaced))
                    TextField("ASR Model", text: $vm.asrModel)
                        .font(.system(.body, design: .monospaced))
                    HStack {
                        SecureField(
                            vm.hasSavedASRToken ? String(localized: "Saved (enter to replace)") : String(localized: "API Key"),
                            text: $vm.asrTokenInput
                        )
                        .font(.system(.body, design: .monospaced))
                        if vm.hasSavedASRToken {
                            Button("Clear") { vm.applyConfig(clearASRToken: true) }
                        }
                    }
                    EditableSliderRow(
                        "ASR Timeout",
                        value: $vm.backendConfig.asrTimeoutS,
                        in: 3...120,
                        step: 1,
                        decimals: 0,
                        unit: "s",
                        fieldWidth: 52
                    )
                }
            }

            Section("Voice Activity Detection (VAD)") {
                Picker("VAD Backend", selection: $vm.backendConfig.vadBackend) {
                    Text("Silero ONNX").tag("silero")
                    Text("Auto").tag("auto")
                    Text("Energy").tag("energy")
                }
                .pickerStyle(.segmented)

                EditableSliderRow(
                    "Silero Speech Threshold",
                    value: $vm.backendConfig.vadSileroThreshold,
                    in: 0.10...0.95,
                    step: 0.05,
                    decimals: 2,
                    unit: "",
                    fieldWidth: 56
                )

                EditableSliderRow(
                    "Energy Floor (dBFS)",
                    value: $vm.backendConfig.vadSpeechDbfs,
                    in: -80...(-10),
                    step: 1,
                    decimals: 0,
                    unit: "dB",
                    fieldWidth: 52
                )

                Stepper(value: $vm.backendConfig.vadStartMs, in: 30...1000, step: 30) {
                    HStack {
                        Text("Speech Start Trigger")
                        Spacer()
                        Text("\(vm.backendConfig.vadStartMs) ms")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Stepper(value: $vm.backendConfig.vadHangoverMs, in: 100...3000, step: 50) {
                    HStack {
                        Text("Silence Hangover")
                        Spacer()
                        Text("\(vm.backendConfig.vadHangoverMs) ms")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Enable streaming partial transcripts", isOn: $vm.backendConfig.vadStreamingPartial)

                if vm.backendConfig.vadStreamingPartial {
                    Stepper(value: $vm.backendConfig.vadPartialMinMs, in: 100...2000, step: 50) {
                        HStack {
                            Text("Partial Min Duration")
                            Spacer()
                            Text("\(vm.backendConfig.vadPartialMinMs) ms")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Stepper(value: $vm.backendConfig.vadPartialIntervalMs, in: 100...2000, step: 50) {
                        HStack {
                            Text("Partial Update Interval")
                            Spacer()
                            Text("\(vm.backendConfig.vadPartialIntervalMs) ms")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            saveApplySection
        }
    }

    // MARK: - 3. Vision & Agent

    private var visionAgentTab: some View {
        Form {
            Section("Screen Capture") {
                EditableIntSliderRow(
                    "Max Screenshot Edge",
                    value: $vm.backendConfig.captureMaxEdge,
                    in: 640...3840,
                    step: 64,
                    unit: "px",
                    fieldWidth: 62
                )

                EditableIntSliderRow(
                    "JPEG Quality",
                    value: $vm.backendConfig.captureJpegQuality,
                    in: 30...95,
                    step: 1,
                    unit: "%",
                    fieldWidth: 52
                )

                Picker("Coordinate Space", selection: $vm.backendConfig.agentCoordSpace) {
                    Text("Pixel").tag("pixel")
                    Text("Normalized (0–1000)").tag("normalized")
                }
                .pickerStyle(.segmented)
            }

            Section("Proactive Screen Watch") {
                Toggle("Enable proactive screen-change watch", isOn: $vm.backendConfig.agentProactiveScreenWatch)
                Toggle("Auto capture screen frames", isOn: $vm.backendConfig.agentAutoCaptureScreen)

                EditableSliderRow(
                    "Min Watch Interval",
                    value: $vm.backendConfig.agentWatchMinIntervalS,
                    in: 0.1...5.0,
                    step: 0.1,
                    decimals: 1,
                    unit: "s",
                    fieldWidth: 52
                )

                EditableSliderRow(
                    "Screen Change Threshold",
                    value: $vm.backendConfig.agentWatchMinChangeRatio,
                    in: 0.005...0.30,
                    step: 0.005,
                    displayMultiplier: 100.0,
                    decimals: 1,
                    unit: "%",
                    fieldWidth: 54
                )

                EditableSliderRow(
                    "Post-Action Cooldown",
                    value: $vm.backendConfig.agentWatchPostActionCooldownS,
                    in: 0.1...5.0,
                    step: 0.1,
                    decimals: 1,
                    unit: "s",
                    fieldWidth: 52
                )

                EditableSliderRow(
                    "Active Stream Interval",
                    value: $vm.backendConfig.agentActiveStreamMinIntervalS,
                    in: 0.05...1.0,
                    step: 0.01,
                    decimals: 2,
                    unit: "s",
                    fieldWidth: 56
                )

                EditableSliderRow(
                    "Active Stream Change Threshold",
                    value: $vm.backendConfig.agentActiveStreamMinChangeRatio,
                    in: 0.005...0.30,
                    step: 0.005,
                    displayMultiplier: 100.0,
                    decimals: 1,
                    unit: "%",
                    fieldWidth: 54
                )

                Stepper(value: $vm.backendConfig.agentThinkFrameIntervalMs, in: 50...2000, step: 20) {
                    HStack {
                        Text("Think Frame Interval")
                        Spacer()
                        Text("\(vm.backendConfig.agentThinkFrameIntervalMs) ms")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Execution & Safety") {
                Picker("Reflection Mode", selection: $vm.backendConfig.agentReflectMode) {
                    Text("Always Verify").tag("always")
                    Text("Smart (GUI Tasks)").tag("smart")
                }
                .pickerStyle(.segmented)

                Stepper(value: $vm.backendConfig.agentMaxStepsPerTask, in: 1...100, step: 1) {
                    HStack {
                        Text("Max Steps per Task")
                        Spacer()
                        Text("\(vm.backendConfig.agentMaxStepsPerTask)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Stepper(value: $vm.backendConfig.agentFastBurstMaxSteps, in: 1...50, step: 1) {
                    HStack {
                        Text("Fast Burst Max Steps")
                        Spacer()
                        Text("\(vm.backendConfig.agentFastBurstMaxSteps)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Stepper(value: $vm.backendConfig.agentPostActionSettleMs, in: 0...3000, step: 20) {
                    HStack {
                        Text("Post-Action Settle Delay")
                        Spacer()
                        Text("\(vm.backendConfig.agentPostActionSettleMs) ms")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Act early on partial speech", isOn: $vm.backendConfig.agentEarlyActionOnPartial)

                if vm.backendConfig.agentEarlyActionOnPartial {
                    Stepper(value: $vm.backendConfig.agentEarlyActionMinChars, in: 1...20, step: 1) {
                        HStack {
                            Text("Early Action Min Characters")
                            Spacer()
                            Text("\(vm.backendConfig.agentEarlyActionMinChars)")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Stepper(value: $vm.backendConfig.agentEarlyActionMaxPerUtterance, in: 1...20, step: 1) {
                        HStack {
                            Text("Early Actions per Utterance")
                            Spacer()
                            Text("\(vm.backendConfig.agentEarlyActionMaxPerUtterance)")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Toggle("Allow slow model to run Bash commands", isOn: $vm.backendConfig.agentAllowSlowBash)

                if vm.backendConfig.agentAllowSlowBash {
                    EditableSliderRow(
                        "Bash Command Timeout",
                        value: $vm.backendConfig.agentSlowBashTimeoutS,
                        in: 5...300,
                        step: 5,
                        decimals: 0,
                        unit: "s",
                        fieldWidth: 52
                    )

                    Stepper(value: $vm.backendConfig.agentSlowMaxToolRounds, in: 1...50, step: 1) {
                        HStack {
                            Text("Max Slow Tool Rounds")
                            Spacer()
                            Text("\(vm.backendConfig.agentSlowMaxToolRounds)")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            saveApplySection
        }
    }

    // MARK: - 4. Memory & History

    private var memoryTab: some View {
        Form {
            Section("Context Window") {
                Stepper(value: $vm.backendConfig.contextMaxTokens, in: 8192...262144, step: 8192) {
                    HStack {
                        Text("Max Context Tokens")
                        Spacer()
                        Text("\(vm.backendConfig.contextMaxTokens)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Stepper(value: $vm.backendConfig.contextReserveOutputTokens, in: 512...32768, step: 512) {
                    HStack {
                        Text("Reserved Output Tokens")
                        Spacer()
                        Text("\(vm.backendConfig.contextReserveOutputTokens)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                EditableSliderRow(
                    "Eviction Threshold",
                    value: $vm.backendConfig.contextEvictHighRatio,
                    in: 0.50...0.98,
                    step: 0.05,
                    displayMultiplier: 100.0,
                    decimals: 0,
                    unit: "%",
                    fieldWidth: 50
                )

                EditableSliderRow(
                    "Idle Rollover Threshold",
                    value: $vm.backendConfig.contextRolloverIdleRatio,
                    in: 0.40...0.95,
                    step: 0.05,
                    displayMultiplier: 100.0,
                    decimals: 0,
                    unit: "%",
                    fieldWidth: 50
                )

                EditableSliderRow(
                    "Target Retention Ratio",
                    value: $vm.backendConfig.contextEvictTargetRatio,
                    in: 0.20...0.85,
                    step: 0.05,
                    displayMultiplier: 100.0,
                    decimals: 0,
                    unit: "%",
                    fieldWidth: 50
                )

                Toggle("Compact evicted history into summary", isOn: $vm.backendConfig.contextCompactEvictedSummary)
                Toggle("Pre-warm KV cache after rollover", isOn: $vm.backendConfig.contextPrefillOnRollover)
            }

            Section("Persistent Memory & Storage") {
                Toggle("Keep desktop memory across sessions", isOn: $vm.backendConfig.contextPersistentDesktopMemory)
                Toggle("Restore recent memory on launch", isOn: $vm.backendConfig.contextRestoreRecentMemory)

                HStack {
                    TextField("History Directory", text: $vm.backendConfig.contextRunsDir)
                        .font(.system(.body, design: .monospaced))
                    Button("Reveal in Finder") {
                        vm.revealRunsDirInFinder()
                    }
                }
            }

            saveApplySection

            Section("History Cleanup") {
                HStack {
                    if let status = vm.historyStatusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Permanently removes saved task logs, memory history, and screenshots.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear History & Screenshots", role: .destructive) {
                        showClearHistoryConfirm = true
                    }
                    .disabled(vm.isClearingHistory)
                }
            }
        }
        .alert("Clear History & Screenshots?", isPresented: $showClearHistoryConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History & Screenshots", role: .destructive) {
                vm.clearAllHistory()
            }
        } message: {
            Text("All saved task logs, conversation memory, and captured screenshots in the history directory will be permanently deleted.")
        }
    }

    // MARK: - 5. General

    private var generalTab: some View {
        Form {
            Section("Language") {
                Picker("Interface Language", selection: $vm.appLanguage) {
                    Text("Follow System").tag("system")
                    Text("简体中文").tag("zh-Hans")
                    Text("English").tag("en")
                }
                if vm.languageChangedNeedsRelaunch {
                    HStack {
                        Text("Relaunch to apply language to menus and window titles.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Relaunch App") {
                            vm.relaunchApp()
                        }
                    }
                }
            }

            Section("Runtime Connection") {
                TextField("Backend WebSocket URL", text: $vm.brainWSURL)
                    .font(.system(.body, design: .monospaced))
                HStack {
                    Text("Status: \(String(localized: String.LocalizationValue(vm.connection.rawValue.capitalized)))")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reconnect") { vm.bootAndConnect() }
                }
            }

            Section("Control Target (Desktop & Phone)") {
                Picker("Target Device", selection: Binding(
                    get: { vm.deviceTarget },
                    set: { vm.applyDeviceTarget(target: $0) }
                )) {
                    Text("macOS Desktop").tag("auto")
                    Text("Android Phone (ADB)").tag("android")
                }
                .pickerStyle(.segmented)

                if vm.deviceTarget == "android" {
                    HStack {
                        TextField("ADB Serial (blank = auto first USB/Wi-Fi phone)", text: $vm.adbSerial)
                            .font(.system(.body, design: .monospaced))
                            .onSubmit { vm.applyDeviceTarget() }
                        Button("Refresh ADB") {
                            Task { await vm.syncDeviceFromBackend(scanADB: true) }
                        }
                        Button("Open Live Phone Mirror") {
                            vm.openPhoneConsole()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if !vm.adbDevices.isEmpty {
                        Text("Detected ADB devices: \(vm.adbDevices.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect an Android phone with USB Debugging enabled (or `adb connect <ip>:5555`). Speak into your Mac mic to control the phone.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Behavior") {
                Picker("Indicator Style", selection: $vm.indicatorStyle) {
                    Text("Top Circular Indicator (New)").tag(FloatingIndicatorStyle.orb)
                    Text("Bottom Companion Bar (Classic)").tag(FloatingIndicatorStyle.bar)
                }
                .pickerStyle(.segmented)
                Text("Left-click the top indicator to start/pause voice, right-click for menu; model clicks pass through automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Allow desktop control (Drive mode)", isOn: $vm.driveMode)
                Toggle("Non-intrusive cursor mode (avoid stealing mouse)", isOn: $vm.nonIntrusiveCursorMode)
                Text("Prefers Accessibility clicks without moving the pointer, restores your cursor after fallback clicks, and yields while you move the mouse.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Show virtual AI cursor overlay", isOn: $vm.virtualCursorEnabled)
                Toggle("Route short replies & transcripts to bottom captions", isOn: $vm.routeRepliesToCaptions)
                Toggle("Let model see MiniSkydive's own windows", isOn: $vm.letModelSeeOwnWindow)
            }
        }
    }

    // MARK: - 6. Shortcuts

    private var shortcutsTab: some View {
        Form {
            Section("Global Shortcuts") {
                ShortcutRecorderRow(
                    title: "Mute / resume 7×24 live voice listening",
                    kind: .toggleVoice,
                    binding: vm.toggleVoiceShortcut,
                    activeRecording: $recordingShortcut,
                    onUpdate: { vm.updateShortcut(.toggleVoice, binding: $0) }
                )
                ShortcutRecorderRow(
                    title: "Show or hide the Floating Companion Bar",
                    kind: .toggleBar,
                    binding: vm.toggleBarShortcut,
                    activeRecording: $recordingShortcut,
                    onUpdate: { vm.updateShortcut(.toggleBar, binding: $0) }
                )
                ShortcutRecorderRow(
                    title: "Toggle interactive Metal screen drawing mode",
                    kind: .toggleDraw,
                    binding: vm.toggleDrawShortcut,
                    activeRecording: $recordingShortcut,
                    onUpdate: { vm.updateShortcut(.toggleDraw, binding: $0) }
                )
                HStack {
                    Text("Click a shortcut and press a modifier + key combination.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset Defaults") {
                        recordingShortcut = nil
                        vm.resetShortcutsToDefaults()
                    }
                }
            }

            Section("Safety Controls") {
                shortcutRow("Esc", "Clear screen ink / stop the current task")
                shortcutRow("Esc × 2", "Pause 7×24 voice & screen watch immediately")
            }
        }
        .onChange(of: recordingShortcut) { active in
            vm.hotkeys.setPausedForRecording(active != nil)
        }
        .onDisappear {
            recordingShortcut = nil
            vm.hotkeys.setPausedForRecording(false)
        }
    }

    private func shortcutRow(_ keys: String, _ desc: LocalizedStringKey) -> some View {
        HStack {
            Text(keys)
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .frame(width: 90, alignment: .leading)
            Text(desc)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 7. Permissions

    private var permissionsTab: some View {
        Form {
            Section("macOS Privacy & Security") {
                permissionRow(
                    title: "Screen Recording",
                    detail: "Required for live vision context and proactive screen watch.",
                    granted: vm.hasScreenPermission,
                    action: { vm.requestScreenPermission() }
                )
                permissionRow(
                    title: "Accessibility",
                    detail: "Required to click, type, scroll, and execute shortcuts on macOS.",
                    granted: vm.hasAccessibilityPermission,
                    action: { vm.requestAccessibilityPermission() }
                )
                permissionRow(
                    title: "Microphone",
                    detail: "Required for 7×24 real-time streaming voice input.",
                    granted: vm.hasMicPermission,
                    action: { vm.requestMicPermission() }
                )
            }

            Section {
                HStack(spacing: 12) {
                    Button("Refresh Status") {
                        vm.refreshPermissions()
                    }
                    Button("Relaunch App") {
                        vm.relaunchApp()
                    }
                }
                Text("Tip: After replacing MiniSkydive with a newer build, if a switch in System Settings already shows ON but isn't recognized, select MiniSkydive, click '−' to remove it, then '+' to re-add it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func permissionRow(title: LocalizedStringKey, detail: LocalizedStringKey, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button("Grant…", action: action)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct ShortcutRecorderRow: View {
    let title: LocalizedStringKey
    let kind: MiniSkydiveViewModel.ShortcutKind
    let binding: ShortcutBinding
    @Binding var activeRecording: MiniSkydiveViewModel.ShortcutKind?
    let onUpdate: (ShortcutBinding) -> Void

    @State private var monitor: Any? = nil

    private var isRecording: Bool {
        activeRecording == kind
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Button(isRecording ? String(localized: "Press shortcut…") : binding.displayString) {
                if isRecording {
                    activeRecording = nil
                } else {
                    activeRecording = kind
                }
            }
            .font(.system(.body, design: .monospaced).weight(.medium))
            .buttonStyle(.bordered)
            .tint(isRecording ? MSDesign.indigo : nil)
        }
        .onChange(of: activeRecording) { newValue in
            if newValue == kind {
                startMonitor()
            } else {
                stopMonitor()
            }
        }
        .onDisappear {
            stopMonitor()
        }
    }

    private func startMonitor() {
        stopMonitor()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == MiniSkydiveConstants.escapeKeyCode {
                activeRecording = nil
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let mods = ShortcutBinding.carbonModifiers(from: flags)
            // Require at least one modifier so single letters do not hijack typing globally.
            guard mods != 0 else { return nil }
            onUpdate(ShortcutBinding(keyCode: UInt32(event.keyCode), carbonModifiers: mods))
            activeRecording = nil
            return nil
        }
    }

    private func stopMonitor() {
        if let mon = monitor {
            NSEvent.removeMonitor(mon)
            monitor = nil
        }
    }
}

private struct EditableSliderRow: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let displayMultiplier: Double
    let decimals: Int
    let unit: String
    let fieldWidth: CGFloat

    @State private var draft: String = ""
    @FocusState private var isFocused: Bool

    init(
        _ title: LocalizedStringKey,
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        step: Double,
        displayMultiplier: Double = 1.0,
        decimals: Int = 0,
        unit: String = "",
        fieldWidth: CGFloat = 56
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.displayMultiplier = displayMultiplier
        self.decimals = decimals
        self.unit = unit
        self.fieldWidth = fieldWidth
    }

    private func formatted(_ raw: Double) -> String {
        let shown = raw * displayMultiplier
        if decimals == 0 {
            return "\(Int(shown.rounded()))"
        }
        return String(format: "%.\(decimals)f", shown)
    }

    private func commitDraft() {
        let cleaned = draft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "px", with: "")
            .replacingOccurrences(of: "dB", with: "")
            .replacingOccurrences(of: "s", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(cleaned), parsed.isFinite {
            let scaled = parsed / displayMultiplier
            value = min(max(scaled, range.lowerBound), range.upperBound)
        }
        draft = formatted(value)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            Slider(value: $value, in: range, step: step)
            HStack(spacing: 3) {
                TextField("", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: fieldWidth)
                    .focused($isFocused)
                    .onSubmit { commitDraft() }
                    .onChange(of: isFocused) { focused in
                        if !focused { commitDraft() }
                    }
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
        .onAppear { draft = formatted(value) }
        .onChange(of: value) { newVal in
            if !isFocused {
                draft = formatted(newVal)
            }
        }
    }
}

private struct EditableIntSliderRow: View {
    let title: LocalizedStringKey
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    let unit: String
    let fieldWidth: CGFloat

    init(
        _ title: LocalizedStringKey,
        value: Binding<Int>,
        in range: ClosedRange<Int>,
        step: Int = 1,
        unit: String = "",
        fieldWidth: CGFloat = 58
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.unit = unit
        self.fieldWidth = fieldWidth
    }

    var body: some View {
        EditableSliderRow(
            title,
            value: Binding(
                get: { Double(value) },
                set: { value = Int($0.rounded()) }
            ),
            in: Double(range.lowerBound)...Double(range.upperBound),
            step: Double(step),
            decimals: 0,
            unit: unit,
            fieldWidth: fieldWidth
        )
    }
}
