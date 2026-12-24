"""Unit tests for Volcengine / Doubao SAUC v3 bi-directional streaming ASR & hybrid VAD gating."""
from __future__ import annotations

import asyncio
import gzip
import json
import struct
from typing import Any

import pytest
from starlette.testclient import TestClient

from skydive_agent.agent.runtime import SkyDiveRuntime
from skydive_agent.api.server import create_app
from skydive_agent.audio.asr import DynamicASR, make_asr
from skydive_agent.audio.volcengine_asr import (
    COMPRESSION_GZIP,
    FLAG_NEG_WITH_SEQUENCE,
    FLAG_POS_SEQUENCE,
    MSG_AUDIO_ONLY_REQUEST,
    MSG_ERROR_SERVER_RESPONSE,
    MSG_FULL_CLIENT_REQUEST,
    MSG_FULL_SERVER_RESPONSE,
    SERIALIZATION_JSON,
    VolcengineStreamingASR,
    VolcengineUtteranceTracker,
    build_sauc_header,
    build_sauc_headers,
    build_sauc_request_payload,
    encode_audio_chunk,
    encode_full_client_request,
    parse_sauc_response,
)
from skydive_agent.config import ASRConfig, AppConfig, VADConfig, load_config
from skydive_agent.context.history_store import HistoryStore
from skydive_agent.llm.client import LLMCallResult


def _make_server_frame(payload: dict[str, Any], *, sequence: int = 1, is_last: bool = False) -> bytes:
    body = gzip.compress(json.dumps(payload, ensure_ascii=False).encode("utf-8"))
    flags = FLAG_NEG_WITH_SEQUENCE if is_last else FLAG_POS_SEQUENCE
    seq = -abs(sequence) if is_last else abs(sequence)
    header = build_sauc_header(
        msg_type=MSG_FULL_SERVER_RESPONSE,
        flags=flags,
        serialization=SERIALIZATION_JSON,
        compression=COMPRESSION_GZIP,
    )
    return header + struct.pack(">iI", seq, len(body)) + body


def _make_error_frame(code: int, message: str) -> bytes:
    body = gzip.compress(message.encode("utf-8"))
    header = build_sauc_header(
        msg_type=MSG_ERROR_SERVER_RESPONSE,
        flags=0x0,
        serialization=SERIALIZATION_JSON,
        compression=COMPRESSION_GZIP,
    )
    return header + struct.pack(">II", code, len(body)) + body


def test_sauc_v3_binary_framing_and_parsing():
    cfg = ASRConfig(
        mode="volcengine",
        language="zh",
        volc_api_key_value="ak-secret-xyz",
        volc_resource_id="volc.seedasr.sauc.duration",
        volc_end_window_size_ms=700,
        volc_force_to_speech_ms=1000,
        volc_enable_nonstream=True,
    )
    headers = build_sauc_headers(cfg)
    assert headers["x-api-key"] == "ak-secret-xyz"
    assert headers["X-Api-Resource-Id"] == "volc.seedasr.sauc.duration"
    assert len(headers["X-Api-Connect-Id"]) >= 32

    req_payload = build_sauc_request_payload(cfg, sample_rate=16000)
    assert req_payload["audio"]["rate"] == 16000
    assert req_payload["request"]["end_window_size"] == 700
    assert req_payload["request"]["force_to_speech_time"] == 1000
    assert req_payload["request"]["enable_nonstream"] is True
    assert req_payload["request"]["show_utterances"] is True
    assert req_payload["request"]["language"] == "zh-CN"

    full_pkt = encode_full_client_request(req_payload, sequence=1)
    assert full_pkt[0] == 0x11
    assert (full_pkt[1] >> 4) == MSG_FULL_CLIENT_REQUEST
    assert (full_pkt[1] & 0x0F) == FLAG_POS_SEQUENCE
    seq, size = struct.unpack(">iI", full_pkt[4:12])
    assert seq == 1
    decoded_req = json.loads(gzip.decompress(full_pkt[12 : 12 + size]).decode("utf-8"))
    assert decoded_req["request"]["end_window_size"] == 700

    chunk_pkt = encode_audio_chunk(b"\x01\x02" * 100, sequence=2, is_last=False)
    assert (chunk_pkt[1] >> 4) == MSG_AUDIO_ONLY_REQUEST
    assert (chunk_pkt[1] & 0x0F) == FLAG_POS_SEQUENCE
    assert struct.unpack(">i", chunk_pkt[4:8])[0] == 2

    last_pkt = encode_audio_chunk(b"", sequence=3, is_last=True)
    assert (last_pkt[1] >> 4) == MSG_AUDIO_ONLY_REQUEST
    assert (last_pkt[1] & 0x0F) == FLAG_NEG_WITH_SEQUENCE
    assert struct.unpack(">i", last_pkt[4:8])[0] == -3

    srv_raw = _make_server_frame(
        {"result": {"utterances": [{"text": "打开浏览器", "definite": True}]}},
        sequence=4,
        is_last=True,
    )
    parsed = parse_sauc_response(srv_raw)
    assert parsed.msg_type == MSG_FULL_SERVER_RESPONSE
    assert parsed.sequence == -4
    assert parsed.is_last is True
    assert parsed.payload["result"]["utterances"][0]["text"] == "打开浏览器"

    err_parsed = parse_sauc_response(_make_error_frame(45000001, "invalid app key"))
    assert err_parsed.msg_type == MSG_ERROR_SERVER_RESPONSE
    assert err_parsed.error_code == 45000001
    assert "invalid app key" in err_parsed.error_message


def test_utterance_tracker_emits_multi_sentence_deltas_without_duplicates():
    tracker = VolcengineUtteranceTracker()

    # Sentence 1 partial
    ev1 = tracker.feed({"result": {"utterances": [{"text": "打开", "definite": False}]}})
    assert ev1 == [("打开", False)]
    # Duplicate partial suppressed
    assert tracker.feed({"result": {"utterances": [{"text": "打开", "definite": False}]}}) == []
    # Sentence 1 finalized (two-pass refined)
    ev2 = tracker.feed({"result": {"utterances": [{"text": "打开浏览器。", "definite": True}]}})
    assert ev2 == [("打开浏览器。", True)]
    # Sentence 2 starts in same connection -> must NOT re-emit sentence 1
    ev3 = tracker.feed(
        {
            "result": {
                "utterances": [
                    {"text": "打开浏览器。", "definite": True},
                    {"text": "搜索 OpenRouter", "definite": False},
                ]
            }
        }
    )
    assert ev3 == [("搜索 OpenRouter", False)]
    # Final packet flushes remaining non-definite tail as final
    ev4 = tracker.feed(
        {
            "result": {
                "utterances": [
                    {"text": "打开浏览器。", "definite": True},
                    {"text": "搜索 OpenRouter", "definite": False},
                ]
            }
        },
        is_last=True,
    )
    assert ev4 == [("搜索 OpenRouter", True)]


class _FakeVolcWS:
    def __init__(self, responses: list[bytes]) -> None:
        self.sent: list[bytes] = []
        self._responses = list(responses)
        self.closed = False

    async def send(self, data: bytes) -> None:
        self.sent.append(data)

    async def close(self) -> None:
        self.closed = True

    def __aiter__(self):
        return self

    async def __anext__(self) -> bytes:
        if not self._responses:
            raise StopAsyncIteration
        await asyncio.sleep(0)
        return self._responses.pop(0)


def test_volcengine_streaming_asr_transcribe_one_shot():
    captured_headers: dict[str, str] = {}
    fake_ws = _FakeVolcWS(
        [
            _make_server_frame({"result": {"utterances": [{"text": "打开", "definite": False}]}}, sequence=1),
            _make_server_frame(
                {"result": {"utterances": [{"text": "打开浏览器。", "definite": True}]}},
                sequence=2,
                is_last=True,
            ),
        ]
    )

    async def fake_connect(url: str, headers: dict[str, str], timeout: float) -> _FakeVolcWS:
        assert "bigmodel_async" in url
        captured_headers.update(headers)
        return fake_ws

    cfg = ASRConfig(
        mode="volcengine",
        volc_api_key_value="my-secret",
        volc_resource_id="volc.seedasr.sauc.duration",
    )
    asr = VolcengineStreamingASR(cfg, connect=fake_connect)
    ev = asyncio.run(asr.transcribe(b"\x01\x00" * 2400, 16000))
    assert ev.text == "打开浏览器。"
    assert ev.is_final is True
    assert captured_headers["x-api-key"] == "my-secret"
    # Sent at least init frame + 1 positive audio chunk + 1 negative final audio frame
    assert len(fake_ws.sent) >= 3
    assert (fake_ws.sent[0][1] >> 4) == MSG_FULL_CLIENT_REQUEST
    assert (fake_ws.sent[-1][1] & 0x0F) == FLAG_NEG_WITH_SEQUENCE
    assert fake_ws.closed is True


class _StubLLM:
    def __init__(self) -> None:
        self.last_usage: dict[str, Any] = {}
        self.last_ttft_ms: float | None = 5.0

    async def stream_fast_action(self, messages):
        yield 'done "ok"\n'

    async def reflect_low_thinking(self, messages) -> LLMCallResult:
        return LLMCallResult(content='{"task_completed":true,"should_continue":false,"next_action_plan":""}')

    async def aclose(self) -> None:
        return None


def test_volcengine_config_api_persistence_and_secret_isolation(tmp_path, monkeypatch):
    monkeypatch.delenv("SKYDIVE_VOLC_ASR_API_KEY", raising=False)
    monkeypatch.delenv("VOLC_ASR_API_KEY", raising=False)

    user_cfg_path = tmp_path / "user_config.json"
    cfg = AppConfig(vad=VADConfig(backend="energy"), asr=ASRConfig(mode="local"))
    cfg.context.runs_dir = str(tmp_path / "runs")
    rt = SkyDiveRuntime(cfg, llm=_StubLLM(), asr=make_asr(cfg.asr), history=HistoryStore(cfg.context.runs_dir, session_id="volc"))
    app = create_app(runtime=rt, user_config_path=user_cfg_path)

    with TestClient(app) as client:
        r = client.post(
            "/v1/config",
            json={
                "asr": {
                    "mode": "volcengine",
                    "volc_api_key": "volc-secret-token-xyz",
                    "volc_resource_id": "volc.bigasr.sauc.duration",
                    "volc_end_window_size_ms": 99999,
                    "volc_force_to_speech_ms": 50,
                    "volc_enable_nonstream": False,
                    "volc_idle_disconnect_s": 0.2,
                }
            },
        )
        assert r.status_code == 200
        asr_body = r.json()["asr"]
        assert asr_body["mode"] == "volcengine"
        assert asr_body["volc_resource_id"] == "volc.bigasr.sauc.duration"
        assert asr_body["has_volc_api_key"] is True
        assert asr_body["volc_end_window_size_ms"] == 3000
        assert asr_body["volc_force_to_speech_ms"] == 200
        assert asr_body["volc_enable_nonstream"] is False
        assert asr_body["volc_idle_disconnect_s"] == 1.5
        assert isinstance(rt.asr, DynamicASR)
        assert rt.asr.name == "volcengine:volc.bigasr.sauc.duration"

        # Secret API key must NEVER be persisted in user_config.json
        persisted = user_cfg_path.read_text(encoding="utf-8")
        assert "volc-secret-token-xyz" not in persisted
        reloaded = load_config(None, user_config_path=user_cfg_path)
        assert reloaded.asr.mode == "volcengine"
        assert reloaded.asr.volc_end_window_size_ms == 3000
        assert reloaded.asr.volc_api_key() is None

        # Clearing API key independently works
        cleared = client.post("/v1/config", json={"asr": {"volc_api_key": ""}}).json()["asr"]
        assert cleared["has_volc_api_key"] is False


def test_session_hybrid_vad_gated_volcengine_streaming(tmp_path):
    """Verify SkydiveAppSession gates Volcengine streaming via local VAD and routes partial/final transcripts."""
    opened_streams: list[_FakeVolcWS] = []

    class _ControlledFakeWS:
        def __init__(self) -> None:
            self.sent: list[bytes] = []
            self.queue: asyncio.Queue[bytes | None] = asyncio.Queue()
            self.closed = False

        async def send(self, data: bytes) -> None:
            self.sent.append(data)
            # Once first audio chunk arrives, emit partial then definite final
            if len(self.sent) == 2:
                await self.queue.put(
                    _make_server_frame({"result": {"utterances": [{"text": "帮我", "definite": False}]}}, sequence=1)
                )
                await self.queue.put(
                    _make_server_frame(
                        {"result": {"utterances": [{"text": "帮我打开设置。", "definite": True}]}},
                        sequence=2,
                    )
                )
            elif (data[1] & 0x0F) == FLAG_NEG_WITH_SEQUENCE:
                await self.queue.put(_make_server_frame({"result": {}}, sequence=3, is_last=True))
                await self.queue.put(None)

        async def close(self) -> None:
            self.closed = True
            await self.queue.put(None)

        def __aiter__(self):
            return self

        async def __anext__(self) -> bytes:
            item = await self.queue.get()
            if item is None:
                raise StopAsyncIteration
            return item

    async def fake_connect(url: str, headers: dict[str, str], timeout: float) -> _ControlledFakeWS:
        ws = _ControlledFakeWS()
        opened_streams.append(ws)  # type: ignore[arg-type]
        return ws

    asr_cfg = ASRConfig(
        mode="volcengine",
        volc_api_key_value="ak-live",
        volc_idle_disconnect_s=1.5,
    )
    cfg = AppConfig(
        vad=VADConfig(backend="energy", speech_dbfs=-35.0, start_ms=60, hangover_ms=100),
        asr=asr_cfg,
    )
    cfg.context.runs_dir = str(tmp_path / "runs")
    volc_asr = VolcengineStreamingASR(asr_cfg, connect=fake_connect)
    dyn_asr = DynamicASR(asr_cfg, volc_asr=volc_asr)
    rt = SkyDiveRuntime(cfg, llm=_StubLLM(), asr=dyn_asr, history=HistoryStore(cfg.context.runs_dir, session_id="live"))
    app = create_app(runtime=rt)

    # 24 kHz loud speech PCM (200 ms = 4800 samples)
    loud_24k = struct.pack("<" + "h" * 4800, *([12000, -12000] * 2400))
    header = struct.pack(">BdI", 2, 0.1, 1)

    with TestClient(app) as client, client.websocket_connect("/v1/session") as ws:
        ws.send_json({"type": "session.create", "id": "1", "ts": 0.0, "data": {"client": "test", "mode": "dry-run"}})
        created = ws.receive_json()
        assert created["type"] == "session.created"

        ws.send_bytes(header + loud_24k)
        seen_transcripts: list[tuple[str, bool]] = []
        for _ in range(25):
            ev = ws.receive_json()
            if ev.get("type") == "live.transcript":
                d = ev["data"]
                seen_transcripts.append((d["text"], d["final"]))
                if d["final"]:
                    break
        assert ("帮我", False) in seen_transcripts
        assert ("帮我打开设置。", True) in seen_transcripts
        assert len(opened_streams) == 1

