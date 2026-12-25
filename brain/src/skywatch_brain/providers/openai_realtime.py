from __future__ import annotations

import array
import asyncio
import base64
import json
import logging
import time
import uuid
from collections import deque
from typing import Any

import websockets
from openai import AsyncOpenAI

from ..config import Settings
from ..grounding import parse_som_or_box_json
from ..protocol import HDFrameMetadata, WireRect
from ..tools import SYSTEM_PROMPT, TOOL_SPECS
from .base import LiveProvider, ProviderCallbacks

logger = logging.getLogger("skywatch.openai")


def upsample_pcm16_16k_to_24k(pcm_bytes: bytes) -> bytes:
    """Lightweight 3:2 linear resampler (16kHz -> 24kHz mono signed Int16 LE)."""
    if len(pcm_bytes) < 4:
        return pcm_bytes
    src = array.array("h")
    src.frombytes(pcm_bytes[: len(pcm_bytes) - (len(pcm_bytes) % 2)])
    n = len(src)
    if n < 2:
        return pcm_bytes

    out_len = (n * 3) // 2
    dst = array.array("h", [0] * out_len)
    for j in range(out_len):
        pos = (j * 2.0) / 3.0
        idx = int(pos)
        frac = pos - idx
        if idx + 1 < n:
            val = src[idx] * (1.0 - frac) + src[idx + 1] * frac
        else:
            val = src[-1]
        dst[j] = max(-32768, min(32767, round(val)))
    return dst.tobytes()


class OpenAIRealtimeProvider(LiveProvider):
    """OpenAI Realtime provider with sliding-window screen-frame pruning to prevent context blowup."""

    name = "openai"
    MAX_SCREEN_CONTEXT_ITEMS = 2

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.model = settings.skywatch_openai_realtime_model
        self.vision_model = settings.skywatch_openai_vision_model
        self._client = AsyncOpenAI(api_key=settings.openai_api_key)
        self._callbacks: ProviderCallbacks | None = None
        self._ws: Any = None
        self._runner_task: asyncio.Task[None] | None = None
        self._stop_event = asyncio.Event()
        self._send_lock = asyncio.Lock()
        self._latest_jpeg: bytes | None = None
        self._last_image_sent_ts: float = 0.0
        self._screen_item_ids: deque[str] = deque()
        self._agent_text_buf: str = ""
        self._response_active: bool = False

    async def start(self, callbacks: ProviderCallbacks) -> None:
        self._callbacks = callbacks
        self._stop_event.clear()
        self._screen_item_ids.clear()
        self._runner_task = asyncio.create_task(self._session_loop(), name="openai-realtime-loop")

    async def stop(self) -> None:
        self._stop_event.set()
        if self._ws:
            try:
                await self._ws.close()
            except Exception as exc:
                logger.debug("OpenAI ws close error: %s", exc)
        if self._runner_task:
            self._runner_task.cancel()
            try:
                await self._runner_task
            except asyncio.CancelledError:
                pass
            self._runner_task = None
        self._ws = None
        self._screen_item_ids.clear()

    async def send_audio_pcm16(self, pcm_16khz: bytes) -> None:
        ws = self._ws
        if not ws or not pcm_16khz:
            return
        pcm_24k = upsample_pcm16_16k_to_24k(pcm_16khz)
        b64 = base64.b64encode(pcm_24k).decode("ascii")
        await self._send_json({"type": "input_audio_buffer.append", "audio": b64})

    async def send_video_jpeg(self, jpeg: bytes) -> None:
        self._latest_jpeg = jpeg
        now = time.monotonic()
        if self._ws and (now - self._last_image_sent_ts) >= 3.5:
            self._last_image_sent_ts = now
            await self._attach_screen_context_pruned(jpeg)

    async def send_text(self, text: str, ax_summary: str | None = None) -> None:
        if not self._ws:
            if self._callbacks:
                await self._callbacks.on_status("error", "OpenAI Realtime session is still connecting...")
            return

        if self._latest_jpeg:
            self._last_image_sent_ts = time.monotonic()
            await self._attach_screen_context_pruned(self._latest_jpeg)

        prompt_text = text
        if ax_summary:
            prompt_text = f"{text}\n\n[Active macOS Window Accessibility Tree]\n{ax_summary}"

        await self._send_json(
            {
                "type": "conversation.item.create",
                "item": {
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": prompt_text}],
                },
            }
        )
        await self._send_json({"type": "response.create"})

    async def interrupt(self, reason: str) -> None:
        if not self._ws or not self._response_active:
            return
        self._response_active = False
        await self._send_json({"type": "response.cancel"})

    async def locate_in_hd_frame(
        self,
        jpeg: bytes,
        target: str,
        meta: HDFrameMetadata,
        som_legend: str = "",
    ) -> tuple[int | None, WireRect | None]:
        try:
            b64 = base64.b64encode(jpeg).decode("ascii")
            prompt = (
                f'Locate the exact UI element described as: "{target}".\n'
                f"Numbered Set-of-Mark boxes visible in image:\n{som_legend or '(none)'}\n\n"
                'If a numbered box matches, return ONLY JSON: {"found": true, "som_id": <int>}.\n'
                'Otherwise return ONLY JSON: {"found": true, "box_2d": [ymin, xmin, ymax, xmax]} '
                "with integers normalized to 0..1000. If absent, return {\"found\": false}."
            )
            resp = await self._client.chat.completions.create(
                model=self.vision_model,
                response_format={"type": "json_object"},
                messages=[
                    {
                        "role": "user",
                        "content": [
                            {"type": "text", "text": prompt},
                            {
                                "type": "image_url",
                                "image_url": {"url": f"data:image/jpeg;base64,{b64}", "detail": "high"},
                            },
                        ],
                    }
                ],
            )
            text = resp.choices[0].message.content or ""
            return parse_som_or_box_json(text, meta)
        except Exception as exc:
            logger.warning("OpenAI HD/SoM grounding failed: %s", exc)
            return None, None

    async def generate_plan(self, prompt: str, jpeg: bytes | None = None) -> str:
        content: list[dict[str, Any]] = [{"type": "text", "text": prompt}]
        if jpeg:
            b64 = base64.b64encode(jpeg).decode("ascii")
            content.append(
                {
                    "type": "image_url",
                    "image_url": {"url": f"data:image/jpeg;base64,{b64}", "detail": "high"},
                }
            )
        resp = await self._client.chat.completions.create(
            model=self.vision_model,
            response_format={"type": "json_object"},
            messages=[{"role": "user", "content": content}],
        )
        return resp.choices[0].message.content or ""

    async def _attach_screen_context_pruned(self, jpeg: bytes) -> None:
        """Maintains a bounded sliding window of screen-frame items to prevent context overflow."""
        item_id = f"scr_{uuid.uuid4().hex[:16]}"
        b64 = base64.b64encode(jpeg).decode("ascii")
        await self._send_json(
            {
                "type": "conversation.item.create",
                "item": {
                    "id": item_id,
                    "type": "message",
                    "role": "user",
                    "content": [
                        {
                            "type": "input_image",
                            "image_url": f"data:image/jpeg;base64,{b64}",
                        }
                    ],
                },
            }
        )
        self._screen_item_ids.append(item_id)
        while len(self._screen_item_ids) > self.MAX_SCREEN_CONTEXT_ITEMS:
            stale_id = self._screen_item_ids.popleft()
            await self._send_json({"type": "conversation.item.delete", "item_id": stale_id})

    async def _send_json(self, obj: dict[str, Any]) -> None:
        ws = self._ws
        if not ws:
            return
        async with self._send_lock:
            try:
                await ws.send(json.dumps(obj, ensure_ascii=False))
            except Exception as exc:
                logger.debug("OpenAI send_json error: %s", exc)

    async def _session_loop(self) -> None:
        callbacks = self._callbacks
        if not callbacks:
            return

        url = f"wss://api.openai.com/v1/realtime?model={self.model}"
        headers = {
            "Authorization": f"Bearer {self.settings.openai_api_key}",
        }
        tools_payload = [
            {
                "type": "function",
                "name": spec["name"],
                "description": spec["description"],
                "parameters": spec["parameters"],
            }
            for spec in TOOL_SPECS
        ]

        while not self._stop_event.is_set():
            try:
                await callbacks.on_status("watching", f"正在连接 OpenAI Realtime ({self.model})…")
                async with websockets.connect(url, additional_headers=headers, max_size=16 * 1024 * 1024) as ws:
                    self._ws = ws
                    self._screen_item_ids.clear()
                    await self._send_json(
                        {
                            "type": "session.update",
                            "session": {
                                "type": "realtime",
                                "model": self.model,
                                "instructions": SYSTEM_PROMPT,
                                "output_modalities": ["audio"],
                                "audio": {
                                    "input": {
                                        "format": {"type": "audio/pcm", "rate": 24000},
                                        "noise_reduction": {"type": "far_field"},
                                        "transcription": {"model": "gpt-4o-transcribe"},
                                        "turn_detection": {
                                            "type": "semantic_vad",
                                            "eagerness": "medium",
                                            "create_response": True,
                                            "interrupt_response": True,
                                        },
                                    },
                                    "output": {
                                        "format": {"type": "audio/pcm", "rate": 24000},
                                        "voice": "marin",
                                    },
                                },
                                "tools": tools_payload,
                                "tool_choice": "auto",
                            },
                        }
                    )
                    await callbacks.on_status("listening", f"OpenAI Realtime 已就绪 ({self.model})")

                    async for raw in ws:
                        if self._stop_event.is_set():
                            break
                        if isinstance(raw, str):
                            await self._handle_event(json.loads(raw), callbacks)
            except asyncio.CancelledError:
                break
            except Exception as exc:
                self._ws = None
                logger.exception("OpenAI Realtime session error")
                await callbacks.on_status("error", f"OpenAI Realtime disconnected: {exc}")
                await asyncio.sleep(2.0)

        self._ws = None

    async def _handle_event(self, event: dict[str, Any], callbacks: ProviderCallbacks) -> None:
        ev_type = event.get("type", "")

        if ev_type in {"session.created", "session.updated"}:
            logger.info("OpenAI Realtime %s (model=%s)", ev_type, self.model)
            return

        if ev_type == "input_audio_buffer.speech_started":
            logger.info("OpenAI VAD: speech_started")
            await callbacks.on_barge_in()
            return

        if ev_type == "input_audio_buffer.speech_stopped":
            logger.info("OpenAI VAD: speech_stopped")
            await callbacks.on_status("thinking", "正在思考…")
            return

        if ev_type == "response.created":
            self._response_active = True
            return

        if ev_type in {"response.audio.delta", "response.output_audio.delta"}:
            delta = event.get("delta")
            if delta:
                await callbacks.on_audio_pcm16(base64.b64decode(delta))
            return

        if ev_type in {"response.audio_transcript.delta", "response.output_audio_transcript.delta", "response.text.delta"}:
            delta = event.get("delta", "")
            if delta:
                self._agent_text_buf += delta
                await callbacks.on_agent_text(self._agent_text_buf)
            return

        if ev_type in {"response.done", "response.audio_transcript.done"}:
            if ev_type == "response.done":
                self._response_active = False
                self._agent_text_buf = ""
                await callbacks.on_status("listening", "正在聆听…")
            return

        if ev_type == "conversation.item.input_audio_transcription.completed":
            tr = event.get("transcript")
            if tr:
                logger.info("OpenAI user transcript: %s", tr.strip())
                await callbacks.on_user_transcript(tr.strip())
            return

        if ev_type == "response.function_call_arguments.done":
            call_id = event.get("call_id", "")
            name = event.get("name", "")
            raw_args = event.get("arguments", "{}")
            try:
                args = json.loads(raw_args) if isinstance(raw_args, str) else dict(raw_args)
            except json.JSONDecodeError:
                args = {}

            result = await callbacks.on_tool_call(call_id, name, args)
            await self._send_json(
                {
                    "type": "conversation.item.create",
                    "item": {
                        "type": "function_call_output",
                        "call_id": call_id,
                        "output": json.dumps(result, ensure_ascii=False),
                    },
                }
            )
            await self._send_json({"type": "response.create"})
            return

        if ev_type == "error":
            err = event.get("error", {})
            msg = err.get("message", str(err))
            logger.error("OpenAI Realtime server error: %s", err)
            await callbacks.on_status("error", f"OpenAI error: {msg}")
