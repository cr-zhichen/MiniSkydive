"""Volcengine / Doubao SAUC v3 bi-directional streaming ASR client (`bigmodel_async`).

Implements the Volcengine v3 binary WebSocket framing protocol:
  - 4-byte header: version(4) | header_size(4) | msg_type(4) | flags(4) | serial(4) | compress(4) | reserved(8)
  - Full client request (0x1): GZIP-compressed JSON config with `end_window_size`, `force_to_speech_time`,
    `show_utterances=true`, and optional `enable_nonstream=true` (two-pass refinement).
  - Audio-only chunks (0x2): GZIP-compressed 16 kHz mono PCM16 with positive sequence (0x1) and
    negative sequence end-of-stream packet (0x3).
  - Full server response (0x9) & error frame (0xF): parsed into incremental `definite=False` partials
    and `definite=True` finalized utterances.
"""
from __future__ import annotations

import asyncio
import gzip
import json
import struct
import time
import uuid
from dataclasses import dataclass
from typing import Any, Awaitable, Callable

from ..config import ASRConfig

PROTOCOL_VERSION = 0x1
DEFAULT_HEADER_SIZE = 0x1  # 4 bytes

MSG_FULL_CLIENT_REQUEST = 0x1
MSG_AUDIO_ONLY_REQUEST = 0x2
MSG_FULL_SERVER_RESPONSE = 0x9
MSG_ERROR_SERVER_RESPONSE = 0xF

FLAG_NO_SEQUENCE = 0x0
FLAG_POS_SEQUENCE = 0x1
FLAG_NEG_NO_SEQUENCE = 0x2
FLAG_NEG_WITH_SEQUENCE = 0x3

SERIALIZATION_NONE = 0x0
SERIALIZATION_JSON = 0x1

COMPRESSION_NONE = 0x0
COMPRESSION_GZIP = 0x1

DEFAULT_VOLC_ENDPOINT = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
CHUNK_BYTES_100MS = 3200  # 16 kHz * 2 bytes/sample * 0.1 s

_LANG_MAP = {
    "zh": "zh-CN",
    "yue": "zh-CN",
    "en": "en-US",
    "ja": "ja-JP",
    "ko": "ko-KR",
}


def build_sauc_header(
    *,
    msg_type: int,
    flags: int = FLAG_NO_SEQUENCE,
    serialization: int = SERIALIZATION_JSON,
    compression: int = COMPRESSION_GZIP,
) -> bytes:
    b0 = ((PROTOCOL_VERSION & 0x0F) << 4) | (DEFAULT_HEADER_SIZE & 0x0F)
    b1 = ((msg_type & 0x0F) << 4) | (flags & 0x0F)
    b2 = ((serialization & 0x0F) << 4) | (compression & 0x0F)
    return struct.pack("!BBBB", b0, b1, b2, 0x00)


def encode_full_client_request(payload: dict[str, Any], *, sequence: int = 1) -> bytes:
    raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    body = gzip.compress(raw)
    header = build_sauc_header(
        msg_type=MSG_FULL_CLIENT_REQUEST,
        flags=FLAG_POS_SEQUENCE,
        serialization=SERIALIZATION_JSON,
        compression=COMPRESSION_GZIP,
    )
    return header + struct.pack(">iI", sequence, len(body)) + body


def encode_audio_chunk(pcm: bytes, *, sequence: int, is_last: bool = False) -> bytes:
    body = gzip.compress(pcm) if pcm else b""
    compression = COMPRESSION_GZIP if pcm else COMPRESSION_NONE
    flags = FLAG_NEG_WITH_SEQUENCE if is_last else FLAG_POS_SEQUENCE
    seq_val = -abs(sequence) if is_last else abs(sequence)
    header = build_sauc_header(
        msg_type=MSG_AUDIO_ONLY_REQUEST,
        flags=flags,
        serialization=SERIALIZATION_NONE,
        compression=compression,
    )
    return header + struct.pack(">iI", seq_val, len(body)) + body


@dataclass(frozen=True)
class SaucServerFrame:
    msg_type: int
    flags: int
    sequence: int | None = None
    is_last: bool = False
    error_code: int | None = None
    payload: dict[str, Any] | None = None
    error_message: str = ""


def parse_sauc_response(data: bytes) -> SaucServerFrame:
    if len(data) < 4:
        raise ValueError("Volcengine SAUC frame shorter than 4 bytes")
    b0, b1, b2, _ = struct.unpack("!BBBB", data[:4])
    header_bytes = (b0 & 0x0F) * 4
    msg_type = (b1 >> 4) & 0x0F
    flags = b1 & 0x0F
    serialization = (b2 >> 4) & 0x0F
    compression = b2 & 0x0F
    offset = header_bytes

    if msg_type == MSG_ERROR_SERVER_RESPONSE:
        if len(data) < offset + 8:
            raise ValueError("Malformed SAUC error frame")
        err_code, payload_size = struct.unpack(">II", data[offset : offset + 8])
        offset += 8
        raw = data[offset : offset + payload_size]
        if compression == COMPRESSION_GZIP and raw:
            raw = gzip.decompress(raw)
        err_msg = raw.decode("utf-8", errors="replace").strip()
        return SaucServerFrame(
            msg_type=msg_type,
            flags=flags,
            is_last=True,
            error_code=err_code,
            error_message=err_msg,
        )

    sequence: int | None = None
    if flags & 0x01:
        if len(data) < offset + 4:
            raise ValueError("Malformed SAUC frame missing sequence")
        sequence = struct.unpack(">i", data[offset : offset + 4])[0]
        offset += 4
    is_last = bool(flags & 0x02) or (sequence is not None and sequence < 0)

    payload_obj: dict[str, Any] | None = None
    if len(data) >= offset + 4:
        payload_size = struct.unpack(">I", data[offset : offset + 4])[0]
        offset += 4
        raw = data[offset : offset + payload_size]
        if compression == COMPRESSION_GZIP and raw:
            raw = gzip.decompress(raw)
        if serialization == SERIALIZATION_JSON and raw:
            parsed = json.loads(raw.decode("utf-8"))
            if isinstance(parsed, dict):
                payload_obj = parsed

    return SaucServerFrame(
        msg_type=msg_type,
        flags=flags,
        sequence=sequence,
        is_last=is_last,
        payload=payload_obj,
    )


def _volc_language(lang: str) -> str:
    cleaned = (lang or "").strip()
    if not cleaned:
        return ""
    return _LANG_MAP.get(cleaned.lower(), cleaned)


def build_sauc_request_payload(cfg: ASRConfig, *, sample_rate: int = 16000) -> dict[str, Any]:
    req: dict[str, Any] = {
        "model_name": "bigmodel",
        "result_type": "full",
        "enable_itn": True,
        "enable_punc": True,
        "enable_ddc": True,
        "show_utterances": True,
        "enable_nonstream": bool(cfg.volc_enable_nonstream),
        "end_window_size": max(200, min(3000, int(cfg.volc_end_window_size_ms))),
        "force_to_speech_time": max(200, min(10000, int(cfg.volc_force_to_speech_ms))),
    }
    if lang := _volc_language(cfg.language):
        req["language"] = lang
    return {
        "user": {"uid": "miniskydive"},
        "audio": {
            "format": "pcm",
            "codec": "raw",
            "rate": sample_rate,
            "bits": 16,
            "channel": 1,
        },
        "request": req,
    }


def build_sauc_headers(cfg: ASRConfig) -> dict[str, str]:
    api_key = cfg.volc_api_key() or ""
    resource_id = (cfg.volc_resource_id or "volc.seedasr.sauc.duration").strip() or "volc.seedasr.sauc.duration"
    if not api_key:
        raise RuntimeError(
            "Volcengine ASR requires an API Key (configure in Settings -> Speech & Audio)."
        )
    return {
        "x-api-key": api_key,
        "X-Api-Resource-Id": resource_id,
        "X-Api-Connect-Id": str(uuid.uuid4()),
    }


class VolcengineUtteranceTracker:
    """Tracks multi-utterance streaming results so each `definite=True` sentence emits once."""

    def __init__(self) -> None:
        self._emitted_definite_count: int = 0
        self._last_partial: str = ""
        self._emitted_any_definite: bool = False

    def feed(self, payload: dict[str, Any] | None, *, is_last: bool = False) -> list[tuple[str, bool]]:
        if not isinstance(payload, dict):
            return []
        result = payload.get("result")
        if not isinstance(result, dict):
            return []
        utterances = result.get("utterances")
        events: list[tuple[str, bool]] = []

        if isinstance(utterances, list) and utterances:
            # Emit newly finalized definite utterances in order
            while self._emitted_definite_count < len(utterances):
                u = utterances[self._emitted_definite_count]
                if not isinstance(u, dict) or not u.get("definite"):
                    break
                text = str(u.get("text") or "").strip()
                self._emitted_definite_count += 1
                self._last_partial = ""
                if text:
                    self._emitted_any_definite = True
                    events.append((text, True))

            # Collect remaining active non-definite utterances
            tail_parts = [
                str(u.get("text") or "").strip()
                for u in utterances[self._emitted_definite_count :]
                if isinstance(u, dict) and str(u.get("text") or "").strip()
            ]
            tail_text = " ".join(tail_parts).strip()
            if tail_text:
                if is_last:
                    self._emitted_definite_count = len(utterances)
                    self._last_partial = ""
                    self._emitted_any_definite = True
                    events.append((tail_text, True))
                elif tail_text != self._last_partial:
                    self._last_partial = tail_text
                    events.append((tail_text, False))
            return events

        # Fallback when response carries only `result.text` without `utterances`
        full_text = str(result.get("text") or "").strip()
        if not full_text:
            return []
        if is_last:
            if not self._emitted_any_definite:
                self._emitted_any_definite = True
                self._last_partial = ""
                events.append((full_text, True))
        elif full_text != self._last_partial:
            self._last_partial = full_text
            events.append((full_text, False))
        return events


async def _default_ws_connect(url: str, headers: dict[str, str], open_timeout: float = 10.0) -> Any:
    import websockets

    return await websockets.connect(
        url,
        additional_headers=headers,
        open_timeout=open_timeout,
        max_size=8 * 1024 * 1024,
    )


class VolcengineLiveStream:
    """Single full-duplex Volcengine SAUC v3 streaming session gated by local VAD."""

    def __init__(
        self,
        cfg: ASRConfig,
        *,
        sample_rate: int = 16000,
        on_partial: Callable[[str, float], Awaitable[None]],
        on_final: Callable[[str, float], Awaitable[None]],
        on_error: Callable[[Exception], Awaitable[None]],
        connect: Callable[[str, dict[str, str], float], Awaitable[Any]] = _default_ws_connect,
    ) -> None:
        self.cfg = cfg
        self.sample_rate = sample_rate
        self._on_partial = on_partial
        self._on_final = on_final
        self._on_error = on_error
        self._connect = connect

        self._ws: Any = None
        self._seq: int = 1
        self._pcm_buf = bytearray()
        self._send_lock = asyncio.Lock()
        self._recv_task: asyncio.Task[Any] | None = None
        self._done_event = asyncio.Event()
        self._tracker = VolcengineUtteranceTracker()
        self._t0: float = 0.0
        self._closing: bool = False
        self._closed: bool = False

    @property
    def is_open(self) -> bool:
        return self._ws is not None and not self._closing and not self._closed

    async def open(self) -> None:
        url = (self.cfg.volc_endpoint or DEFAULT_VOLC_ENDPOINT).strip() or DEFAULT_VOLC_ENDPOINT
        headers = build_sauc_headers(self.cfg)
        self._t0 = time.perf_counter()
        self._ws = await self._connect(url, headers, float(self.cfg.timeout_s))
        init_frame = encode_full_client_request(
            build_sauc_request_payload(self.cfg, sample_rate=self.sample_rate),
            sequence=self._seq,
        )
        await self._ws.send(init_frame)
        self._recv_task = asyncio.create_task(self._recv_loop())

    async def _recv_loop(self) -> None:
        assert self._ws is not None
        try:
            async for raw in self._ws:
                if not isinstance(raw, (bytes, bytearray)):
                    continue
                frame = parse_sauc_response(bytes(raw))
                if frame.msg_type == MSG_ERROR_SERVER_RESPONSE:
                    raise RuntimeError(
                        f"Volcengine ASR error {frame.error_code}: {frame.error_message or 'unknown error'}"
                    )
                elapsed_ms = (time.perf_counter() - self._t0) * 1000.0
                for text, is_final in self._tracker.feed(frame.payload, is_last=frame.is_last):
                    if is_final:
                        await self._on_final(text, elapsed_ms)
                    else:
                        await self._on_partial(text, elapsed_ms)
                if frame.is_last:
                    break
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            if not self._closed:
                await self._on_error(exc)
        finally:
            self._done_event.set()

    async def push_pcm(self, pcm16k: bytes) -> None:
        if not pcm16k or not self.is_open:
            return
        send_err: Exception | None = None
        async with self._send_lock:
            if not self.is_open:
                return
            self._pcm_buf.extend(pcm16k)
            try:
                while len(self._pcm_buf) >= CHUNK_BYTES_100MS:
                    chunk = bytes(self._pcm_buf[:CHUNK_BYTES_100MS])
                    del self._pcm_buf[:CHUNK_BYTES_100MS]
                    self._seq += 1
                    await self._ws.send(encode_audio_chunk(chunk, sequence=self._seq, is_last=False))
            except Exception as exc:
                send_err = exc
        if send_err is not None:
            was_closed = self._closed
            await self.abort()
            if not was_closed:
                await self._on_error(send_err)

    async def finish_and_close(self, *, drain_timeout_s: float = 2.5) -> None:
        if self._closed or self._closing:
            return
        self._closing = True
        try:
            async with self._send_lock:
                if self._ws is not None:
                    tail = bytes(self._pcm_buf)
                    self._pcm_buf.clear()
                    self._seq += 1
                    try:
                        await self._ws.send(encode_audio_chunk(tail, sequence=self._seq, is_last=True))
                    except Exception:
                        pass
            if self._recv_task is not None and not self._done_event.is_set():
                try:
                    await asyncio.wait_for(self._done_event.wait(), timeout=drain_timeout_s)
                except asyncio.TimeoutError:
                    pass
        finally:
            await self.abort()

    async def abort(self) -> None:
        self._closed = True
        self._closing = True
        if self._recv_task is not None and not self._recv_task.done():
            self._recv_task.cancel()
            try:
                await self._recv_task
            except (asyncio.CancelledError, Exception):
                pass
        self._recv_task = None
        if self._ws is not None:
            ws = self._ws
            self._ws = None
            try:
                await ws.close()
            except Exception:
                pass


class VolcengineStreamingASR:
    """Volcengine / Doubao SAUC v3 ASR supporting both full-duplex live streaming and one-shot `transcribe()`."""

    def __init__(
        self,
        cfg: ASRConfig,
        *,
        connect: Callable[[str, dict[str, str], float], Awaitable[Any]] = _default_ws_connect,
    ) -> None:
        self.cfg = cfg
        self._connect = connect
        self.name = f"volcengine:{cfg.volc_resource_id}"

    def create_live_stream(
        self,
        *,
        sample_rate: int = 16000,
        on_partial: Callable[[str, float], Awaitable[None]],
        on_final: Callable[[str, float], Awaitable[None]],
        on_error: Callable[[Exception], Awaitable[None]],
    ) -> VolcengineLiveStream:
        return VolcengineLiveStream(
            self.cfg,
            sample_rate=sample_rate,
            on_partial=on_partial,
            on_final=on_final,
            on_error=on_error,
            connect=self._connect,
        )

    async def transcribe(self, pcm: bytes, rate: int) -> Any:
        from .asr import ASREvent

        t0 = time.perf_counter()
        finals: list[str] = []
        last_partial: list[str] = [""]
        errors: list[Exception] = []

        async def _on_partial(text: str, _ms: float) -> None:
            last_partial[0] = text

        async def _on_final(text: str, _ms: float) -> None:
            finals.append(text)
            last_partial[0] = ""

        async def _on_error(exc: Exception) -> None:
            errors.append(exc)

        stream = self.create_live_stream(
            sample_rate=rate,
            on_partial=_on_partial,
            on_final=_on_final,
            on_error=_on_error,
        )
        await stream.open()
        try:
            await stream.push_pcm(pcm)
            await stream.finish_and_close(drain_timeout_s=min(5.0, float(self.cfg.timeout_s)))
        finally:
            await stream.abort()

        if errors and not finals and not last_partial[0]:
            raise errors[0]
        parts = [*finals, *([last_partial[0]] if last_partial[0] else [])]
        text = " ".join(p for p in parts if p).strip()
        return ASREvent(text=text, is_final=True, elapsed_ms=(time.perf_counter() - t0) * 1000.0)

    async def aclose(self) -> None:
        return None
