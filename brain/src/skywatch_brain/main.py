from __future__ import annotations

import asyncio
import json
import logging
from typing import Any
from urllib.parse import parse_qs, urlparse

from websockets.asyncio.server import ServerConnection, serve

from .audit import AuditLogger
from .config import Settings
from .grounding import PrecisionGrounder, summarize_ax_tree
from .planner import TaskPlanner
from .protocol import (
    AXWindowSnapshot,
    BinaryFrameType,
    DisplayDescriptor,
    ScreenGeometry,
    WireRect,
    decode_binary_frame,
    decode_hd_frame,
    encode_binary_frame,
    encode_envelope,
)
from .providers import (
    GeminiLiveProvider,
    LiveProvider,
    MockProvider,
    OpenAIRealtimeProvider,
    ProviderCallbacks,
)
from .state import SessionState
from .streaming_engine import StreamingCUAEngine
from .stt import transcribe_ptt_wav
from .tools import ToolExecutor

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("skywatch.brain")


class BrainSession:
    def __init__(self, ws: ServerConnection, settings: Settings) -> None:
        self.ws = ws
        self.settings = settings
        self.audit = AuditLogger()
        self.state = SessionState(
            provider=settings.skywatch_default_provider,
            planner_enabled=settings.skywatch_planner_enabled,
        )
        self._provider: LiveProvider | None = None
        self._ws_send_lock = asyncio.Lock()
        self._mic_chunks_received: int = 0

        self.grounder = PrecisionGrounder(
            state=self.state,
            request_hd_fn=self._request_hd_capture,
            vision_locator_fn=self._locate_in_hd_frame,
        )
        self.tools = ToolExecutor(
            state=self.state,
            grounder=self.grounder,
            send_control=self.send_control,
            audit=self.audit,
            plan_execute_fn=self._run_planner,
        )
        self.planner = TaskPlanner(
            state=self.state,
            generate_plan_fn=self._generate_plan,
            run_tool_fn=self.tools.execute,
            send_control=self.send_control,
            grounder=self.grounder,
        )
        self.engine = StreamingCUAEngine(
            settings=self.settings,
            state=self.state,
            grounder=self.grounder,
            send_control=self.send_control,
            audit=self.audit,
        )
        self._live_voice_enabled: bool = False

    async def run(self) -> None:
        try:
            async for message in self.ws:
                if isinstance(message, bytes):
                    await self._handle_binary(message)
                elif isinstance(message, str):
                    await self._handle_text(message)
        finally:
            await self.close()

    async def close(self) -> None:
        self.state.bump_epoch(reason="disconnect")
        if self._provider:
            await self._provider.stop()
            self._provider = None

    async def send_control(self, msg_type: str, payload: dict[str, Any]) -> None:
        raw = encode_envelope(msg_type, self.state.epoch_id, payload)
        async with self._ws_send_lock:
            try:
                await self.ws.send(raw)
            except Exception as exc:
                logger.debug("WS send_control failed: %s", exc)

    async def send_audio(self, pcm_24khz: bytes) -> None:
        frame = encode_binary_frame(BinaryFrameType.AGENT_PCM16, self.state.epoch_id, pcm_24khz)
        async with self._ws_send_lock:
            try:
                await self.ws.send(frame)
            except Exception as exc:
                logger.debug("WS send_audio failed: %s", exc)

    async def _request_hd_capture(self, request_id: str, roi: WireRect | None) -> None:
        await self.send_control(
            "capture.request_hd",
            {
                "request_id": request_id,
                "roi": roi.model_dump() if roi else None,
            },
        )

    async def _locate_in_hd_frame(
        self,
        jpeg: bytes,
        target: str,
        meta: Any,
        som_legend: str = "",
    ) -> tuple[int | None, WireRect | None]:
        if self._provider:
            return await self._provider.locate_in_hd_frame(jpeg, target, meta, som_legend=som_legend)
        return None, None

    async def _generate_plan(self, prompt: str, jpeg: bytes | None = None) -> str:
        if self._provider:
            return await self._provider.generate_plan(prompt, jpeg=jpeg)
        return "{}"

    async def _run_planner(self, goal: str, epoch_id: int) -> dict[str, Any]:
        task = asyncio.create_task(self.planner.plan_and_execute(goal, epoch_id))
        self.state.active_plan_task = task
        try:
            return await task
        except asyncio.CancelledError:
            return {"ok": False, "error": "interrupted"}
        finally:
            if self.state.active_plan_task is task:
                self.state.active_plan_task = None

    async def _run_streaming_request(self, text: str, epoch_id: int) -> None:
        task = asyncio.create_task(self.engine.run_request(text, epoch_id))
        self.state.active_plan_task = task
        try:
            await task
        except asyncio.CancelledError:
            pass
        finally:
            if self.state.active_plan_task is task:
                self.state.active_plan_task = None

    async def _switch_provider(self, provider_name: str) -> None:
        if self._provider:
            await self._provider.stop()
            self._provider = None

        self.state.provider = provider_name
        active_model = (
            self.settings.skywatch_openai_vision_model
            if provider_name == "openai" and self.settings.openai_api_key
            else (
                self.settings.skywatch_gemini_vision_model
                if self.settings.gemini_api_key
                else "local-demo"
            )
        )

        # Only connect always-on Live WebSocket when user opts into Full-Duplex Live mode;
        # default fast path uses StreamingCUAEngine (GPT-6.1 Terra SSE + Push-to-Talk STT).
        if self._live_voice_enabled:
            provider = self._build_provider(provider_name)
            self._provider = provider
            callbacks = ProviderCallbacks(
                on_audio_pcm16=self.send_audio,
                on_agent_text=lambda txt: self.send_control("hud.status", {"state": "acting", "agent_text": txt}),
                on_user_transcript=lambda txt: self.send_control("hud.status", {"state": "listening", "transcript": txt}),
                on_barge_in=self._handle_barge_in,
                on_status=lambda st, msg: self.send_control(
                    "hud.status",
                    {"state": st, "message": msg, "metrics": self.state.metrics.to_dict()},
                ),
                on_tool_call=self._handle_tool_call,
            )
            await provider.start(callbacks)
            active_model = provider.model
        else:
            await self.send_control(
                "hud.status",
                {
                    "state": "idle",
                    "message": f"就绪 ({active_model} 流式引擎)",
                    "metrics": self.state.metrics.to_dict(),
                },
            )

        await self.send_control(
            "session.ready",
            {
                "provider": provider_name,
                "available_providers": self.settings.available_providers(),
                "model": active_model,
                "has_gemini_key": bool(self.settings.gemini_api_key.strip()),
                "has_openai_key": bool(self.settings.openai_api_key.strip()),
                "planner_enabled": self.state.planner_enabled,
            },
        )

    def _build_provider(self, provider_name: str) -> LiveProvider:
        if provider_name == "gemini" and self.settings.gemini_api_key:
            return GeminiLiveProvider(self.settings)
        if provider_name == "openai" and self.settings.openai_api_key:
            return OpenAIRealtimeProvider(self.settings)

        if self.settings.gemini_api_key:
            return GeminiLiveProvider(self.settings)
        if self.settings.openai_api_key:
            return OpenAIRealtimeProvider(self.settings)
        return MockProvider(reason=f"Missing API key for '{provider_name}'")

    async def _handle_barge_in(self) -> None:
        # Flush agent TTS immediately and cancel any active action/plan,
        # while keeping epoch synced cleanly via audio.flush.
        if self.state.active_plan_task or self.state.pending_actions:
            self.state.bump_epoch(reason="barge_in")
        await self.send_control("audio.flush", {})
        await self.send_control("hud.status", {"state": "listening", "message": "正在听你说话…"})

    async def _handle_tool_call(self, call_id: str, name: str, args: dict[str, Any]) -> dict[str, Any]:
        epoch = self.state.epoch_id
        logger.info("Tool call [%s] %s(%s) epoch=%d", call_id, name, args, epoch)
        res = await self.tools.execute(name, args, epoch_id=epoch)
        latency = res.get("latency_ms")
        await self.send_control(
            "hud.status",
            {
                "state": "watching" if res.get("ok") else "paused",
                "message": f"{name}: {'ok' if res.get('ok') else res.get('error')}",
                "latency_ms": latency,
                "metrics": self.state.metrics.to_dict(),
            },
        )
        return res

    async def _send_settings_state(self) -> None:
        await self.send_control(
            "settings.state",
            self.settings.to_redacted_dict(audit_log_path=str(self.audit.path)),
        )

    async def _handle_text(self, raw: str) -> None:
        try:
            env = json.loads(raw)
        except json.JSONDecodeError:
            return

        msg_type = env.get("type", "")
        epoch_id = int(env.get("epoch_id", self.state.epoch_id))
        payload = env.get("payload") or {}

        if msg_type == "session.hello":
            if "screen" in payload:
                self.state.screen = ScreenGeometry.model_validate(payload["screen"])
            if isinstance(payload.get("displays"), list):
                self.state.displays = [DisplayDescriptor.model_validate(d) for d in payload["displays"]]
            self.state.mode = str(payload.get("mode", self.state.mode))
            self.state.pacing = str(payload.get("pacing", self.state.pacing))
            if "planner_enabled" in payload:
                self.state.planner_enabled = bool(payload["planner_enabled"])
            requested = str(payload.get("provider", self.settings.skywatch_default_provider))
            await self._switch_provider(requested)
            await self._send_settings_state()
            return

        if msg_type == "settings.get":
            await self._send_settings_state()
            return

        if msg_type == "settings.update":
            needs_reconnect = self.settings.apply_update(payload, persist=True)
            self.state.planner_enabled = self.settings.skywatch_planner_enabled
            await self._send_settings_state()
            if needs_reconnect:
                target_provider = str(payload.get("default_provider") or self.state.provider)
                await self._switch_provider(target_provider)
            return

        if msg_type == "ui.config":
            self.state.mode = str(payload.get("mode", self.state.mode))
            self.state.pacing = str(payload.get("pacing", self.state.pacing))
            self.state.mic_enabled = bool(payload.get("mic_enabled", self.state.mic_enabled))
            self.state.screen_enabled = bool(payload.get("screen_enabled", self.state.screen_enabled))
            if "planner_enabled" in payload:
                self.state.planner_enabled = bool(payload["planner_enabled"])
            prev_live = self._live_voice_enabled
            if "live_voice_enabled" in payload and payload["live_voice_enabled"] is not None:
                self._live_voice_enabled = bool(payload["live_voice_enabled"])
            requested = str(payload.get("provider", self.state.provider))
            if requested != self.state.provider or self._live_voice_enabled != prev_live:
                await self._switch_provider(requested)
            return

        if msg_type == "user.interrupt":
            reason = str(payload.get("reason", "user"))
            self.state.bump_epoch(new_epoch=epoch_id, reason=reason)
            await self.send_control("audio.flush", {})
            if self._provider:
                await self._provider.interrupt(reason)
            return

        if msg_type == "user.text":
            text = str(payload.get("text", "")).strip()
            if not text:
                return
            cur_epoch = self.state.bump_epoch(new_epoch=epoch_id, reason="new_user_text")
            # Primary v2.0 fast path: Instant Commands (<5ms) -> GPT-6.1 Terra / Gemini streaming line DSL
            if not self._live_voice_enabled:
                asyncio.create_task(self._run_streaming_request(text, cur_epoch))
                return
            if self._provider:
                ax_summary = summarize_ax_tree(self.state.latest_ax, limit=45)
                await self._provider.send_text(text, ax_summary=ax_summary)
            return

        if msg_type == "display.active":
            try:
                self.state.active_capture_rect = WireRect.model_validate(payload)
                logger.info("Active capture display updated: %s", self.state.active_capture_rect.model_dump())
            except Exception as exc:
                logger.debug("Invalid display.active: %s", exc)
            return

        if msg_type == "ax.snapshot":
            try:
                self.state.latest_ax = AXWindowSnapshot.model_validate(payload)
            except Exception as exc:
                logger.debug("Invalid ax.snapshot: %s", exc)
            return

        if msg_type == "action.result":
            action_id = str(payload.get("action_id", ""))
            self.state.resolve_action(action_id, payload)
            return

        if msg_type == "confirm.decision":
            confirm_id = str(payload.get("confirm_id", ""))
            approved = bool(payload.get("approved", False))
            self.state.resolve_confirm(confirm_id, approved)
            return

    async def _handle_binary(self, data: bytes) -> None:
        decoded = decode_binary_frame(data)
        if not decoded:
            return
        frame_type, _flags, epoch_id, payload = decoded

        if frame_type == BinaryFrameType.MIC_PCM16:
            # Never drop live user microphone audio based on epoch_id!
            self._mic_chunks_received += 1
            if self._mic_chunks_received == 1:
                logger.info("Receiving live mic PCM16 stream from macOS client (%d bytes/chunk).", len(payload))
            if self._provider:
                await self._provider.send_audio_pcm16(payload)
            return

        if frame_type == BinaryFrameType.SCREEN_JPEG:
            self.state.latest_jpeg = payload
            self.state.metrics.frames_sent += 1
            if self._provider:
                await self._provider.send_video_jpeg(payload)
            return

        if frame_type == BinaryFrameType.PTT_WAV:
            cur_epoch = self.state.bump_epoch(new_epoch=epoch_id, reason="ptt_voice")
            await self.send_control("hud.status", {"state": "thinking", "message": "正在识别语音…"})
            transcript = await transcribe_ptt_wav(payload, self.settings, language="zh")
            if not transcript:
                await self.send_control("hud.status", {"state": "idle", "message": "未识别到清晰语音，请重试"})
                return
            await self.send_control(
                "hud.status",
                {"state": "thinking", "transcript": transcript, "message": f"识别：{transcript}"},
            )
            asyncio.create_task(self._run_streaming_request(transcript, cur_epoch))
            return

        if frame_type == BinaryFrameType.HD_SCREEN_JPEG:
            hd = decode_hd_frame(payload)
            if hd:
                meta, jpeg = hd
                self.state.resolve_hd_frame(meta, jpeg)
            return


async def run_server(settings: Settings | None = None) -> None:
    cfg = settings or Settings()

    async def handler(ws: ServerConnection) -> None:
        if cfg.skywatch_token:
            parsed = urlparse(ws.request.path)
            qs = parse_qs(parsed.query)
            token = (qs.get("token") or [""])[0]
            if token != cfg.skywatch_token:
                logger.warning("Rejected unauthorized WS client.")
                await ws.close(code=4401, reason="Unauthorized")
                return

        logger.info("Skywatch macOS client connected.")
        session = BrainSession(ws, cfg)
        await session.run()
        logger.info("Skywatch macOS client disconnected.")

    async with serve(handler, cfg.skywatch_host, cfg.skywatch_port, max_size=16 * 1024 * 1024):
        logger.info(
            "Skywatch Brain listening on ws://%s:%d/ws (providers=%s)",
            cfg.skywatch_host,
            cfg.skywatch_port,
            cfg.available_providers() or ["demo"],
        )
        await asyncio.Future()


def cli() -> None:
    try:
        asyncio.run(run_server())
    except KeyboardInterrupt:
        logger.info("Skywatch Brain stopped.")


if __name__ == "__main__":
    cli()
