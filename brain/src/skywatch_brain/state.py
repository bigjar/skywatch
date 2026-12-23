from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from typing import Any

from .protocol import AXWindowSnapshot, HDFrameMetadata, ScreenGeometry


@dataclass
class SessionState:
    epoch_id: int = 1
    screen: ScreenGeometry = field(default_factory=ScreenGeometry)
    provider: str = "gemini"
    mode: str = "act"  # "guide" | "act"
    pacing: str = "balanced"  # "deliberate" | "balanced" | "fast"
    mic_enabled: bool = False
    screen_enabled: bool = True

    latest_ax: AXWindowSnapshot | None = None
    latest_jpeg: bytes | None = None

    pending_actions: dict[str, asyncio.Future[dict[str, Any]]] = field(default_factory=dict)
    pending_confirms: dict[str, asyncio.Future[bool]] = field(default_factory=dict)
    pending_hd_frames: dict[str, asyncio.Future[tuple[HDFrameMetadata, bytes]]] = field(
        default_factory=dict
    )

    def is_epoch_current(self, epoch_id: int) -> bool:
        return epoch_id >= self.epoch_id

    def bump_epoch(self, new_epoch: int | None = None, reason: str = "interrupt") -> int:
        if new_epoch is not None and new_epoch > self.epoch_id:
            self.epoch_id = new_epoch
        else:
            self.epoch_id += 1

        for fut in list(self.pending_actions.values()):
            if not fut.done():
                fut.set_result({"ok": False, "error": f"interrupted:{reason}"})
        self.pending_actions.clear()

        for fut in list(self.pending_confirms.values()):
            if not fut.done():
                fut.set_result(False)
        self.pending_confirms.clear()

        for fut in list(self.pending_hd_frames.values()):
            if not fut.done():
                fut.cancel()
        self.pending_hd_frames.clear()

        return self.epoch_id

    def pacing_preview_ms(self) -> int:
        return {"deliberate": 400, "balanced": 150, "fast": 0}.get(self.pacing, 150)

    def resolve_action(self, action_id: str, result: dict[str, Any]) -> None:
        fut = self.pending_actions.pop(action_id, None)
        if fut and not fut.done():
            fut.set_result(result)

    def resolve_confirm(self, confirm_id: str, approved: bool) -> None:
        fut = self.pending_confirms.pop(confirm_id, None)
        if fut and not fut.done():
            fut.set_result(approved)

    def resolve_hd_frame(self, meta: HDFrameMetadata, jpeg: bytes) -> None:
        fut = self.pending_hd_frames.pop(meta.request_id, None)
        if fut and not fut.done():
            fut.set_result((meta, jpeg))
