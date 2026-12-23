from __future__ import annotations

import uuid

from ..protocol import HDFrameMetadata, WireRect
from .base import LiveProvider, ProviderCallbacks


class MockProvider(LiveProvider):
    """Offline fallback provider when no API key is configured, supporting local AX/overlay demos."""

    name = "mock"
    model = "local-demo"

    def __init__(self, reason: str = "No API key configured") -> None:
        self._reason = reason
        self._callbacks: ProviderCallbacks | None = None

    async def start(self, callbacks: ProviderCallbacks) -> None:
        self._callbacks = callbacks
        await callbacks.on_status(
            "idle",
            f"Demo mode ({self._reason}). Configure brain/.env or type 'highlight <label>' / 'click <label>'.",
        )

    async def stop(self) -> None:
        self._callbacks = None

    async def send_audio_pcm16(self, pcm_16khz: bytes) -> None:
        return

    async def send_video_jpeg(self, jpeg: bytes) -> None:
        return

    async def send_text(self, text: str, ax_summary: str | None = None) -> None:
        cb = self._callbacks
        if not cb:
            return

        lower = text.strip().lower()
        if lower.startswith("highlight "):
            target = text.strip()[10:].strip()
            res = await cb.on_tool_call(
                f"demo_{uuid.uuid4().hex[:6]}",
                "overlay_highlight",
                {"target": target, "label": f"Target: {target}"},
            )
            await cb.on_agent_text(f"Overlay highlight result: {res}")
        elif lower.startswith("circle "):
            target = text.strip()[7:].strip()
            res = await cb.on_tool_call(
                f"demo_{uuid.uuid4().hex[:6]}",
                "overlay_circle",
                {"target": target, "label": target},
            )
            await cb.on_agent_text(f"Overlay circle result: {res}")
        elif lower.startswith("click "):
            target = text.strip()[6:].strip()
            res = await cb.on_tool_call(
                f"demo_{uuid.uuid4().hex[:6]}",
                "click_target",
                {"target": target},
            )
            await cb.on_agent_text(f"Click result: {res}")
        elif lower == "clear":
            await cb.on_tool_call(f"demo_{uuid.uuid4().hex[:6]}", "overlay_clear", {})
            await cb.on_agent_text("Cleared overlays.")
        else:
            await cb.on_agent_text(
                f"Running in offline demo mode ({self._reason}). "
                "Add GEMINI_API_KEY or OPENAI_API_KEY to brain/.env for live multimodal control, "
                "or test locally with: 'highlight <button>', 'circle <label>', 'click <button>', 'clear'."
            )
        await cb.on_status("idle", "Demo mode ready")

    async def interrupt(self, reason: str) -> None:
        if self._callbacks:
            await self._callbacks.on_status("paused", f"Interrupted ({reason})")

    async def locate_in_hd_frame(
        self,
        jpeg: bytes,
        target: str,
        meta: HDFrameMetadata,
    ) -> WireRect | None:
        return None
