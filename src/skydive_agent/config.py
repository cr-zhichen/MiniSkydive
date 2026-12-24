"""Typed configuration for skydive-agent (defaults -> TOML -> SKYDIVE_DS_* env overrides)."""
from __future__ import annotations

import json
import math
import os
import re
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

_UNICODE_DASH_RE = re.compile(r"[\u2010-\u2015\u2212\ufe58\ufe63\uff0d]")
_NON_VISIBLE_ASCII_RE = re.compile(r"[^\x21-\x7e]+")


def sanitize_ascii_field(raw: str | None) -> str:
    """Normalize mobile/macOS IME punctuation & strip non-ASCII/control/Option-key chars (e.g. '\\xdf' ß, '\\xa0')."""
    if not raw:
        return ""
    s = _UNICODE_DASH_RE.sub("-", raw).replace("：", ":").replace("／", "/").strip()
    return _NON_VISIBLE_ASCII_RE.sub("", s)


def sanitize_api_token(raw: str | None) -> str:
    """Strip whitespace and any non-ASCII bytes from HTTP Bearer tokens so httpx never fails ASCII header encoding."""
    return sanitize_ascii_field(raw)


def _safe_cwd() -> Path | None:
    """Return `Path.cwd()` or `None` if the process working directory was deleted/unmounted."""
    try:
        return Path.cwd()
    except OSError:
        return None


def _default_user_data_dir() -> Path:
    if custom := os.environ.get("SKYDIVE_SUPPORT_DIR", "").strip():
        return Path(custom).expanduser()
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Skydive-Agent"
    if sys.platform == "win32":
        local_appdata = os.environ.get("LOCALAPPDATA")
        base = Path(local_appdata) if local_appdata else (Path.home() / "AppData" / "Local")
        return base / "MiniSkydive"
    return Path.home() / ".local" / "share" / "skydive-agent"


def default_user_config_path() -> Path:
    return _default_user_data_dir() / "user_config.json"


@dataclass
class ServerConfig:
    host: str = "127.0.0.1"
    port: int = 8790
    # Extra Host names (besides localhost and IP addresses) and extra browser origins that may use
    # the local API. Empty by default: only native clients and the brain's own /console page.
    allowed_hosts: list[str] = field(default_factory=list)
    allowed_origins: list[str] = field(default_factory=list)


@dataclass
class LLMConfig:
    dialect: str = "deepseek"  # OpenAI-compatible wire dialect ("deepseek" | "qwen4")
    base_url: str = "http://127.0.0.1:8000/v1"
    model: str = "your-vision-model"
    api_key_env: str = "SKYDIVE_API_TOKEN"
    api_key_value: str = ""
    api_key_cleared: bool = False
    fallback_base_url: str = ""
    fallback_model: str = ""
    fallback_api_key_value: str = ""
    fallback_api_key_cleared: bool = False
    timeout_s: float = 60.0
    action_max_tokens: int = 768
    action_reasoning_effort: str = "none"
    action_thinking_budget: int = 0
    reflect_max_tokens: int = 6144
    reflect_reasoning_effort: str = "low"
    reflect_thinking_budget: int = 0

    def fallback_api_key(self) -> str | None:
        if self.fallback_api_key_cleared:
            return None
        if self.fallback_api_key_value:
            cleaned = sanitize_api_token(self.fallback_api_key_value)
            if cleaned:
                return cleaned
        for env_name in ("SKYDIVE_FALLBACK_API_TOKEN", "SKYDIVE_FALLBACK_API_KEY"):
            if val := os.environ.get(env_name):
                if cleaned := sanitize_api_token(val):
                    return cleaned
        return None

    def api_key(self) -> str | None:
        if self.api_key_cleared:
            return None
        if self.api_key_value:
            cleaned = sanitize_api_token(self.api_key_value)
            if cleaned:
                return cleaned
        for env_name in (
            self.api_key_env,
            "SKYDIVE_LLM_API_KEY",
            "SKYDIVE_API_TOKEN",
            "SKYDIVE_DS_LLM_API_KEY",
            "OPENAI_API_KEY",
        ):
            if env_name and (val := os.environ.get(env_name)):
                if cleaned := sanitize_api_token(val):
                    return cleaned
        return None


@dataclass
class ContextConfig:
    max_tokens: int = 131072  # 128K context window (auto-clamped if server advertises a smaller max_model_len)
    reserve_output_tokens: int = 4096
    evict_high_ratio: float = 0.90
    rollover_idle_ratio: float = 0.85  # Proactive rollover + background KV re-prefill once model output stops
    evict_target_ratio: float = 0.50  # Keep ~50% recent fast/slow interaction tail + compacted summary on rollover
    pin_prefix_tokens: int = 0  # 0 = lock System Prompt only (optional >0 pins earliest N tokens)
    keep_initial_frame: bool = False  # False = avoid pinning stale hours-old screenshots in 7x24 sessions
    compact_evicted_summary: bool = True
    prefill_on_rollover: bool = True
    max_summary_chars: int = 3200
    image_token_estimate: int = 900
    runs_dir: str = "runs"
    persistent_desktop_memory: bool = True
    desktop_memory_id: str = "desktop"
    restore_recent_memory: bool = True


@dataclass
class VADConfig:
    backend: str = "silero"  # silero (local CPU ONNX) | auto | energy
    sample_rate: int = 16000
    frame_ms: int = 30
    speech_dbfs: float = -38.0
    silero_threshold: float = 0.5
    silero_model_path: str = ""
    start_ms: int = 90
    hangover_ms: int = 450
    streaming_partial: bool = True
    partial_min_ms: int = 300
    partial_interval_ms: int = 250


@dataclass
class ASRConfig:
    mode: str = "local"  # local (SenseVoice-Small int8) | volcengine (Doubao SAUC v3) | http | ws | auto | mock
    endpoint: str = "http://127.0.0.1:8001/v1/audio/transcriptions"
    model: str = "FunAudioLLM/SenseVoiceSmall"
    local_model_dir: str = ""
    api_key_env: str = "SKYDIVE_ASR_TOKEN"
    api_key_value: str = ""
    api_key_cleared: bool = False
    language: str = ""
    timeout_s: float = 15.0
    # Volcengine / Doubao SAUC v3 bi-directional streaming ASR
    volc_endpoint: str = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
    volc_resource_id: str = "volc.seedasr.sauc.duration"
    volc_api_key_env: str = "SKYDIVE_VOLC_ASR_API_KEY"
    volc_api_key_value: str = ""
    volc_api_key_cleared: bool = False
    volc_end_window_size_ms: int = 700
    volc_force_to_speech_ms: int = 1000
    volc_enable_nonstream: bool = True
    volc_idle_disconnect_s: float = 4.0

    def api_key(self) -> str | None:
        if self.api_key_cleared:
            return None
        if self.api_key_value:
            cleaned = sanitize_api_token(self.api_key_value)
            if cleaned:
                return cleaned
        for env_name in (self.api_key_env, "SKYDIVE_ASR_API_KEY", "SKYDIVE_ASR_TOKEN", "SKYDIVE_DS_ASR_API_KEY"):
            if env_name and (val := os.environ.get(env_name)):
                if cleaned := sanitize_api_token(val):
                    return cleaned
        return None

    def volc_api_key(self) -> str | None:
        if self.volc_api_key_cleared:
            return None
        if self.volc_api_key_value:
            cleaned = sanitize_api_token(self.volc_api_key_value)
            if cleaned:
                return cleaned
        for env_name in (self.volc_api_key_env, "SKYDIVE_VOLC_ASR_API_KEY", "VOLC_ASR_API_KEY"):
            if env_name and (val := os.environ.get(env_name)):
                if cleaned := sanitize_api_token(val):
                    return cleaned
        return None


@dataclass
class AgentConfig:
    max_steps_per_task: int = 36
    fast_burst_max_steps: int = 12  # Fast closed-loop steps before escalating to slow planner/verifier
    reflect_mode: str = "smart"  # "smart" (skip slow only for pure non-GUI Q&A; ALWAYS verify GUI tasks) | "always"
    coord_space: str = "pixel"  # "pixel" (native WxH screenshot pixels) | "normalized" (0..1000)
    device_target: str = "auto"  # "auto" (macos/windows/linux host) | "macos" | "windows" | "linux" | "android" ("phone")
    adb_serial: str = ""  # Optional Android ADB device serial (e.g. "emulator-5554" or "192.168.1.20:5555")
    adb_path: str = "adb"
    dry_run: bool = True
    virtual_cursor: bool = True  # Show smooth click-through AI virtual pointer overlay on desktop shells
    post_action_settle_ms: int = 250
    post_action_fresh_timeout_ms: int = 400
    auto_capture_screen: bool = False
    # Continuous visual screen-change trigger (audio + vision dual-driven)
    proactive_screen_watch: bool = False
    watch_min_interval_s: float = 0.6
    watch_min_change_ratio: float = 0.03
    watch_post_action_cooldown_s: float = 0.8
    active_stream_min_interval_s: float = 0.12
    active_stream_min_change_ratio: float = 0.012
    think_frame_interval_ms: int = 180
    watch_max_edge: int = 1470
    jpeg_quality: int = 65
    # Streaming partial-speech speculative early execution
    early_action_on_partial: bool = True
    early_action_min_chars: int = 3
    early_action_max_per_utterance: int = 5
    # Slow-model memory recall & controlled bash tool loop
    allow_slow_bash: bool = True
    slow_bash_timeout_s: float = 30.0
    slow_max_tool_rounds: int = 12


@dataclass
class AppConfig:
    server: ServerConfig = field(default_factory=ServerConfig)
    llm: LLMConfig = field(default_factory=LLMConfig)
    context: ContextConfig = field(default_factory=ContextConfig)
    vad: VADConfig = field(default_factory=VADConfig)
    asr: ASRConfig = field(default_factory=ASRConfig)
    agent: AgentConfig = field(default_factory=AgentConfig)


def _apply_section(target: Any, data: dict[str, Any]) -> None:
    for k, v in data.items():
        if hasattr(target, k):
            setattr(target, k, v)


def _load_local_env(env_path: Path) -> None:
    """Populate missing env vars from a local gitignored `.env.local` file."""
    if not env_path.is_file():
        return
    try:
        for raw in env_path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            if "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
                val = val[1:-1]
            if key and key not in os.environ:
                os.environ[key] = val
    except OSError:
        pass


_PERSISTED_CONFIG_FIELDS: dict[str, tuple[str, ...]] = {
    "llm": (
        "dialect",
        "base_url",
        "model",
        "fallback_base_url",
        "fallback_model",
        "timeout_s",
        "action_max_tokens",
        "action_reasoning_effort",
        "action_thinking_budget",
        "reflect_max_tokens",
        "reflect_reasoning_effort",
        "reflect_thinking_budget",
    ),
    "asr": (
        "mode",
        "endpoint",
        "model",
        "language",
        "timeout_s",
        "volc_endpoint",
        "volc_resource_id",
        "volc_end_window_size_ms",
        "volc_force_to_speech_ms",
        "volc_enable_nonstream",
        "volc_idle_disconnect_s",
    ),
    "vad": (
        "backend",
        "speech_dbfs",
        "silero_threshold",
        "start_ms",
        "hangover_ms",
        "streaming_partial",
        "partial_min_ms",
        "partial_interval_ms",
    ),
    "agent": (
        "virtual_cursor",
        "watch_max_edge",
        "jpeg_quality",
        "coord_space",
        "reflect_mode",
        "max_steps_per_task",
        "fast_burst_max_steps",
        "post_action_settle_ms",
        "auto_capture_screen",
        "proactive_screen_watch",
        "watch_min_interval_s",
        "watch_min_change_ratio",
        "watch_post_action_cooldown_s",
        "active_stream_min_interval_s",
        "active_stream_min_change_ratio",
        "think_frame_interval_ms",
        "early_action_on_partial",
        "early_action_min_chars",
        "early_action_max_per_utterance",
        "allow_slow_bash",
        "slow_bash_timeout_s",
        "slow_max_tool_rounds",
    ),
    "context": (
        "max_tokens",
        "reserve_output_tokens",
        "evict_high_ratio",
        "rollover_idle_ratio",
        "evict_target_ratio",
        "compact_evicted_summary",
        "prefill_on_rollover",
        "persistent_desktop_memory",
        "restore_recent_memory",
        "runs_dir",
    ),
}


def save_user_config(cfg: AppConfig, path: str | Path | None = None) -> Path:
    """Persist non-secret user configuration overrides as atomic JSON."""
    target = Path(path).expanduser() if path is not None else default_user_config_path()
    payload: dict[str, dict[str, Any]] = {}
    for sec, keys in _PERSISTED_CONFIG_FIELDS.items():
        obj = getattr(cfg, sec)
        payload[sec] = {k: getattr(obj, k) for k in keys}
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, target)
    return target


def _apply_user_config_overrides(cfg: AppConfig, path: Path) -> None:
    if not path.is_file():
        return
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return
    if not isinstance(raw, dict):
        return
    for sec, allowed_keys in _PERSISTED_CONFIG_FIELDS.items():
        sec_data = raw.get(sec)
        if not isinstance(sec_data, dict):
            continue
        target = getattr(cfg, sec)
        for k in allowed_keys:
            if k not in sec_data:
                continue
            val = sec_data[k]
            cur = getattr(target, k)
            if isinstance(cur, bool):
                if isinstance(val, bool):
                    setattr(target, k, val)
            elif isinstance(cur, int):
                if isinstance(val, int) and not isinstance(val, bool):
                    setattr(target, k, val)
            elif isinstance(cur, float):
                if isinstance(val, (int, float)) and not isinstance(val, bool) and math.isfinite(float(val)):
                    setattr(target, k, float(val))
            elif isinstance(cur, str):
                if isinstance(val, str):
                    setattr(target, k, val)


def load_config(path: str | Path | None = None, *, user_config_path: str | Path | None = None) -> AppConfig:
    cfg = AppConfig()
    config_parent: Path | None = None
    in_app_bundle = False
    if path is not None:
        p = Path(path).expanduser().resolve()
        config_parent = p.parent
        in_app_bundle = ".app/Contents/" in p.as_posix()
        if in_app_bundle:
            _load_local_env(_default_user_data_dir() / ".env.local")
        _load_local_env(p.parent / ".env.local")
        with p.open("rb") as fh:
            raw = tomllib.load(fh)
        for sec in ("server", "llm", "context", "vad", "asr", "agent"):
            if isinstance(raw.get(sec), dict):
                _apply_section(getattr(cfg, sec), raw[sec])

    if user_config_path is not None:
        _apply_user_config_overrides(cfg, Path(user_config_path).expanduser())

    # Resolve relative runs_dir safely: never write inside a signed/read-only `.app` bundle or read-only DMG!
    runs_p = Path(cfg.context.runs_dir).expanduser()
    if not runs_p.is_absolute():
        if config_parent is not None:
            base_dir = _default_user_data_dir() if (in_app_bundle or not os.access(config_parent, os.W_OK)) else config_parent
            cfg.context.runs_dir = str((base_dir / runs_p).resolve())
        else:
            cwd = _safe_cwd()
            if cwd is None or not os.access(cwd, os.W_OK):
                cfg.context.runs_dir = str((_default_user_data_dir() / runs_p).resolve())

    if v := os.environ.get("SKYDIVE_DS_HOST"):
        cfg.server.host = v
    if v := os.environ.get("SKYDIVE_DS_PORT"):
        cfg.server.port = int(v)
    if v := os.environ.get("SKYDIVE_DS_DIALECT"):
        cfg.llm.dialect = v
    if v := (os.environ.get("SKYDIVE_API_BASE_URL") or os.environ.get("SKYDIVE_DS_LLM_BASE_URL") or os.environ.get("OPENAI_BASE_URL")):
        cfg.llm.base_url = v.rstrip("/")
    if v := (os.environ.get("SKYDIVE_MODEL") or os.environ.get("SKYDIVE_DS_LLM_MODEL")):
        cfg.llm.model = v
    if v := (
        os.environ.get("SKYDIVE_LLM_API_KEY")
        or os.environ.get("SKYDIVE_API_TOKEN")
        or os.environ.get("SKYDIVE_DS_LLM_API_KEY")
        or os.environ.get("OPENAI_API_KEY")
    ):
        cfg.llm.api_key_value = v
    if v := (os.environ.get("SKYDIVE_FALLBACK_API_BASE_URL") or os.environ.get("SKYDIVE_FALLBACK_LLM_BASE_URL")):
        cfg.llm.fallback_base_url = v.rstrip("/")
    if v := (os.environ.get("SKYDIVE_FALLBACK_MODEL") or os.environ.get("SKYDIVE_FALLBACK_LLM_MODEL")):
        cfg.llm.fallback_model = v
    if v := (os.environ.get("SKYDIVE_FALLBACK_API_TOKEN") or os.environ.get("SKYDIVE_FALLBACK_API_KEY")):
        cfg.llm.fallback_api_key_value = v
    if v := (os.environ.get("SKYDIVE_ASR_MODE") or os.environ.get("SKYDIVE_DS_ASR_MODE")):
        cfg.asr.mode = v
    if v := os.environ.get("SKYDIVE_LOCAL_ASR_DIR"):
        cfg.asr.local_model_dir = v
    if v := (os.environ.get("SKYDIVE_ASR_URL") or os.environ.get("SKYDIVE_DS_ASR_ENDPOINT")):
        cfg.asr.endpoint = v
    if v := (os.environ.get("SKYDIVE_ASR_MODEL") or os.environ.get("SKYDIVE_DS_ASR_MODEL")):
        cfg.asr.model = v
    if v := (
        os.environ.get("SKYDIVE_ASR_API_KEY")
        or os.environ.get("SKYDIVE_ASR_TOKEN")
        or os.environ.get("SKYDIVE_DS_ASR_API_KEY")
    ):
        cfg.asr.api_key_value = v
    if v := os.environ.get("SKYDIVE_VOLC_ASR_ENDPOINT"):
        cfg.asr.volc_endpoint = v.strip()
    if v := (os.environ.get("SKYDIVE_VOLC_ASR_RESOURCE_ID") or os.environ.get("VOLC_ASR_RESOURCE_ID")):
        cfg.asr.volc_resource_id = v.strip()
    if v := (os.environ.get("SKYDIVE_VOLC_ASR_API_KEY") or os.environ.get("VOLC_ASR_API_KEY")):
        cfg.asr.volc_api_key_value = v.strip()
    if v := os.environ.get("SKYDIVE_DS_DRY_RUN"):
        cfg.agent.dry_run = v.lower() in {"1", "true", "yes", "on"}
    if v := (os.environ.get("SKYDIVE_TARGET") or os.environ.get("SKYDIVE_DEVICE_TARGET")):
        cfg.agent.device_target = v.strip().lower()
    if v := (os.environ.get("SKYDIVE_ADB_SERIAL") or os.environ.get("ANDROID_SERIAL")):
        cfg.agent.adb_serial = v.strip()
    if v := os.environ.get("SKYDIVE_ADB_PATH"):
        cfg.agent.adb_path = v.strip()
    return cfg
