from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from typing import Any

from .protocol import AXWindowSnapshot, DisplayDescriptor, HDFrameMetadata, ScreenGeometry, WireRect


@dataclass
class SessionMetrics:
    ax_hits: int = 0
    som_hits: int = 0
    vision_hits: int = 0
    frames_sent: int = 0
    actions_ok: int = 0

    def to_dict(self) -> dict[str, int]:
        return {
            "ax_hits": self.ax_hits,
            "som_hits": self.som_hits,
            "vision_hits": self.vision_hits,
            "frames_sent": self.frames_sent,
            "actions_ok": self.actions_ok,
        }


@dataclass
class SessionState:
    epoch_id: int = 1
    screen: ScreenGeometry = field(default_factory=ScreenGeometry)
    displays: list[DisplayDescriptor] = field(default_factory=list)
    active_capture_rect: WireRect | None = None
    provider: str = "gemini"
    mode: str = "act"  # "guide" | "background" | "act"
    pacing: str = "balanced"  # "deliberate" | "balanced" | "fast"
    mic_enabled: bool = False
    screen_enabled: bool = True
    planner_enabled: bool = True

    latest_ax: AXWindowSnapshot | None = None
    latest_jpeg: bytes | None = None
    target_pid: int | None = None
    metrics: SessionMetrics = field(default_factory=SessionMetrics)

    active_plan_task: asyncio.Task[Any] | None = None
    pending_actions: dict[str, asyncio.Future[dict[str, Any]]] = field(default_factory=dict)
    pending_confirms: dict[str, asyncio.Future[bool]] = field(default_factory=dict)
    pending_app_auths: dict[str, asyncio.Future[str]] = field(default_factory=dict)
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

        if self.active_plan_task and not self.active_plan_task.done():
            self.active_plan_task.cancel()
        self.active_plan_task = None

        for fut in list(self.pending_actions.values()):
            if not fut.done():
                fut.set_result({"ok": False, "error": f"interrupted:{reason}"})
        self.pending_actions.clear()

        for fut in list(self.pending_confirms.values()):
            if not fut.done():
                fut.set_result(False)
        self.pending_confirms.clear()

        for fut in list(self.pending_app_auths.values()):
            if not fut.done():
                fut.set_result("deny")
        self.pending_app_auths.clear()

        for fut in list(self.pending_hd_frames.values()):
            if not fut.done():
                fut.cancel()
        self.pending_hd_frames.clear()

        return self.epoch_id

    def pacing_preview_ms(self) -> int:
        return {"deliberate": 380, "balanced": 140, "fast": 0}.get(self.pacing, 140)

    def resolve_action(self, action_id: str, result: dict[str, Any]) -> None:
        fut = self.pending_actions.pop(action_id, None)
        if fut and not fut.done():
            fut.set_result(result)

    def resolve_confirm(self, confirm_id: str, approved: bool) -> None:
        fut = self.pending_confirms.pop(confirm_id, None)
        if fut and not fut.done():
            fut.set_result(approved)

    def resolve_app_auth(self, auth_id: str, decision: str) -> None:
        fut = self.pending_app_auths.pop(auth_id, None)
        if fut and not fut.done():
            fut.set_result(decision)

    def resolve_hd_frame(self, meta: HDFrameMetadata, jpeg: bytes) -> None:
        fut = self.pending_hd_frames.pop(meta.request_id, None)
        if fut and not fut.done():
            fut.set_result((meta, jpeg))
