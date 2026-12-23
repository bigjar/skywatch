from __future__ import annotations

import json
import uuid

from ..protocol import HDFrameMetadata, WireRect
from .base import LiveProvider, ProviderCallbacks


class MockProvider(LiveProvider):
    """Offline fallback provider supporting local AX, Overlay, Spotlight, and Planner demos without API keys."""

    name = "mock"
    model = "local-demo"

    def __init__(self, reason: str = "No API key configured") -> None:
        self._reason = reason
        self._callbacks: ProviderCallbacks | None = None

    async def start(self, callbacks: ProviderCallbacks) -> None:
        self._callbacks = callbacks
        await callbacks.on_status(
            "idle",
            f"Demo mode ({self._reason}). Open Preferences to add Gemini/OpenAI keys, or try 'highlight <label>' / 'spotlight <label>'.",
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
                {"target": target, "label": f"Target: {target}", "step_number": 1},
            )
            await cb.on_agent_text(f"Overlay highlight: {res.get('source', res.get('error'))}")
        elif lower.startswith("spotlight "):
            target = text.strip()[10:].strip()
            res = await cb.on_tool_call(
                f"demo_{uuid.uuid4().hex[:6]}",
                "overlay_spotlight",
                {"target": target, "label": target, "step_number": 1},
            )
            await cb.on_agent_text(f"Spotlight: {res.get('source', res.get('error'))}")
        elif lower.startswith("circle "):
            target = text.strip()[7:].strip()
            res = await cb.on_tool_call(
                f"demo_{uuid.uuid4().hex[:6]}",
                "overlay_circle",
                {"target": target, "label": target},
            )
            await cb.on_agent_text(f"Overlay circle: {res.get('source', res.get('error'))}")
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
                f"Offline demo mode ({self._reason}). Click the gear icon (⌘,) to add your Gemini or OpenAI key, "
                "or test locally: 'highlight <label>', 'spotlight <label>', 'click <label>', 'clear'."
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
        som_legend: str = "",
    ) -> tuple[int | None, WireRect | None]:
        return None, None

    async def generate_plan(self, prompt: str, jpeg: bytes | None = None) -> str:
        return json.dumps(
            {
                "goal": "Demo Multi-Step Walkthrough",
                "steps": [
                    {"id": "1", "title": "Inspect Active UI Tree", "tool": "inspect_ui_tree", "args": {}},
                    {"id": "2", "title": "Wait Briefly", "tool": "wait_ms", "args": {"ms": 150}},
                ],
            }
        )
