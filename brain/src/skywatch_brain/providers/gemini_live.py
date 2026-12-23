from __future__ import annotations

import asyncio
import logging
from typing import Any

from google import genai
from google.genai import types

from ..config import Settings
from ..grounding import parse_som_or_box_json
from ..protocol import HDFrameMetadata, WireRect
from ..tools import SYSTEM_PROMPT, TOOL_SPECS
from .base import LiveProvider, ProviderCallbacks

logger = logging.getLogger("skywatch.gemini")


SOM_GROUNDING_PROMPT = """Locate the exact UI element described as: "{target}".
The image may contain numbered Set-of-Mark boxes [1], [2], ... corresponding to:
{som_legend}

If one of the numbered boxes matches the target, return ONLY JSON:
{{"found": true, "som_id": <integer>}}

Otherwise, if the element is visible but not boxed, return ONLY JSON:
{{"found": true, "box_2d": [ymin, xmin, ymax, xmax]}}
where coordinates are integers normalized to 0..1000.

If not visible at all, return {{"found": false}}.
"""


class GeminiLiveProvider(LiveProvider):
    name = "gemini"

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.model = settings.skywatch_gemini_live_model
        self.vision_model = settings.skywatch_gemini_vision_model
        self._client = genai.Client(api_key=settings.gemini_api_key)
        self._callbacks: ProviderCallbacks | None = None
        self._session: Any = None
        self._runner_task: asyncio.Task[None] | None = None
        self._stop_event = asyncio.Event()
        self._send_lock = asyncio.Lock()

    async def start(self, callbacks: ProviderCallbacks) -> None:
        self._callbacks = callbacks
        self._stop_event.clear()
        self._runner_task = asyncio.create_task(self._session_loop(), name="gemini-live-loop")

    async def stop(self) -> None:
        self._stop_event.set()
        if self._runner_task:
            self._runner_task.cancel()
            try:
                await self._runner_task
            except asyncio.CancelledError:
                pass
            self._runner_task = None
        self._session = None

    async def send_audio_pcm16(self, pcm_16khz: bytes) -> None:
        session = self._session
        if not session or not pcm_16khz:
            return
        async with self._send_lock:
            try:
                await session.send_realtime_input(
                    audio=types.Blob(data=pcm_16khz, mime_type="audio/pcm;rate=16000")
                )
            except Exception as exc:
                logger.debug("Gemini send_audio error: %s", exc)

    async def send_video_jpeg(self, jpeg: bytes) -> None:
        session = self._session
        if not session or not jpeg:
            return
        async with self._send_lock:
            try:
                await session.send_realtime_input(
                    video=types.Blob(data=jpeg, mime_type="image/jpeg")
                )
            except Exception as exc:
                logger.debug("Gemini send_video error: %s", exc)

    async def send_text(self, text: str, ax_summary: str | None = None) -> None:
        session = self._session
        if not session:
            if self._callbacks:
                await self._callbacks.on_status("error", "Gemini Live session is still connecting...")
            return

        content_text = text
        if ax_summary:
            content_text = f"{text}\n\n[Active macOS Window Accessibility Tree]\n{ax_summary}"

        async with self._send_lock:
            await session.send_client_content(
                turns=types.Content(role="user", parts=[types.Part(text=content_text)]),
                turn_complete=True,
            )

    async def interrupt(self, reason: str) -> None:
        session = self._session
        if not session:
            return
        async with self._send_lock:
            try:
                await session.send_client_content(
                    turns=types.Content(
                        role="user",
                        parts=[types.Part(text=f"[SYSTEM INTERRUPT: {reason}. Stop immediately and wait.]")],
                    ),
                    turn_complete=True,
                )
            except Exception as exc:
                logger.debug("Gemini interrupt notice error: %s", exc)

    async def locate_in_hd_frame(
        self,
        jpeg: bytes,
        target: str,
        meta: HDFrameMetadata,
        som_legend: str = "",
    ) -> tuple[int | None, WireRect | None]:
        try:
            prompt = SOM_GROUNDING_PROMPT.format(
                target=target,
                som_legend=som_legend or "(no pre-marked boxes)",
            )
            resp = await self._client.aio.models.generate_content(
                model=self.vision_model,
                contents=[
                    types.Part.from_bytes(data=jpeg, mime_type="image/jpeg"),
                    prompt,
                ],
                config=types.GenerateContentConfig(
                    temperature=0.0,
                    response_mime_type="application/json",
                ),
            )
            return parse_som_or_box_json(resp.text or "", meta)
        except Exception as exc:
            logger.warning("Gemini HD/SoM grounding failed: %s", exc)
            return None, None

    async def generate_plan(self, prompt: str, jpeg: bytes | None = None) -> str:
        contents: list[Any] = []
        if jpeg:
            contents.append(types.Part.from_bytes(data=jpeg, mime_type="image/jpeg"))
        contents.append(prompt)
        resp = await self._client.aio.models.generate_content(
            model=self.vision_model,
            contents=contents,
            config=types.GenerateContentConfig(
                temperature=0.1,
                response_mime_type="application/json",
            ),
        )
        return resp.text or ""

    async def _session_loop(self) -> None:
        callbacks = self._callbacks
        if not callbacks:
            return

        config = types.LiveConnectConfig(
            response_modalities=[types.Modality.AUDIO],
            system_instruction=types.Content(parts=[types.Part(text=SYSTEM_PROMPT)]),
            tools=[types.Tool(function_declarations=[types.FunctionDeclaration(**spec) for spec in TOOL_SPECS])],
            output_audio_transcription=types.AudioTranscriptionConfig(),
            input_audio_transcription=types.AudioTranscriptionConfig(),
        )

        while not self._stop_event.is_set():
            try:
                await callbacks.on_status("watching", f"Connecting Gemini Live ({self.model})...")
                async with self._client.aio.live.connect(model=self.model, config=config) as session:
                    self._session = session
                    await callbacks.on_status("listening", f"Gemini Live ready ({self.model})")

                    async for response in session.receive():
                        if self._stop_event.is_set():
                            break
                        await self._handle_server_message(session, response, callbacks)
            except asyncio.CancelledError:
                break
            except Exception as exc:
                self._session = None
                logger.exception("Gemini Live session error")
                await callbacks.on_status("error", f"Gemini Live disconnected: {exc}")
                await asyncio.sleep(2.0)

        self._session = None

    async def _handle_server_message(
        self,
        session: Any,
        response: Any,
        callbacks: ProviderCallbacks,
    ) -> None:
        server_content = getattr(response, "server_content", None)
        if server_content is not None:
            if getattr(server_content, "interrupted", False):
                await callbacks.on_barge_in()

            in_trans = getattr(server_content, "input_transcription", None)
            if in_trans and getattr(in_trans, "text", None):
                await callbacks.on_user_transcript(in_trans.text)

            out_trans = getattr(server_content, "output_transcription", None)
            if out_trans and getattr(out_trans, "text", None):
                await callbacks.on_agent_text(out_trans.text)

            model_turn = getattr(server_content, "model_turn", None)
            if model_turn and getattr(model_turn, "parts", None):
                for part in model_turn.parts:
                    inline = getattr(part, "inline_data", None)
                    if inline and getattr(inline, "data", None):
                        mime = getattr(inline, "mime_type", "") or ""
                        if "audio" in mime or mime == "":
                            await callbacks.on_audio_pcm16(inline.data)
                    text = getattr(part, "text", None)
                    if text:
                        await callbacks.on_agent_text(text)

            if getattr(server_content, "turn_complete", False):
                await callbacks.on_status("listening", "Listening...")

        tool_call = getattr(response, "tool_call", None)
        if tool_call and getattr(tool_call, "function_calls", None):
            responses: list[types.FunctionResponse] = []
            for fc in tool_call.function_calls:
                call_id = getattr(fc, "id", "") or fc.name
                args = dict(fc.args) if fc.args else {}
                result = await callbacks.on_tool_call(call_id, fc.name, args)
                responses.append(
                    types.FunctionResponse(
                        id=call_id,
                        name=fc.name,
                        response=result,
                    )
                )
            if responses:
                async with self._send_lock:
                    await session.send_tool_response(function_responses=responses)
