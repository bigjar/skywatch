from __future__ import annotations

import json
import struct
import time
from enum import IntEnum
from typing import Any, Literal

from pydantic import BaseModel, Field


def now_ms() -> int:
    return int(time.time() * 1000)


class WireRect(BaseModel):
    x: float
    y: float
    w: float
    h: float

    @property
    def center(self) -> tuple[float, float]:
        return (self.x + self.w / 2.0, self.y + self.h / 2.0)


class ScreenGeometry(BaseModel):
    width: float = 1440.0
    height: float = 900.0
    scale: float = 2.0


class DisplayDescriptor(BaseModel):
    id: int = 0
    x: float = 0.0
    y: float = 0.0
    width: float = 1440.0
    height: float = 900.0
    scale: float = 2.0
    is_primary: bool = True


class AXElementNode(BaseModel):
    id: str
    num: int | None = None
    role: str
    subrole: str | None = None
    title: str | None = None
    description: str | None = None
    value: str | None = None
    ancestor: str | None = None
    frame: WireRect
    enabled: bool = True

    @property
    def display_label(self) -> str:
        parts = [p for p in (self.title, self.description, self.value) if p]
        return " | ".join(parts)


class AXWindowSnapshot(BaseModel):
    app_name: str = ""
    bundle_id: str = ""
    pid: int | None = None
    window_title: str = ""
    window_frame: WireRect | None = None
    elements: list[AXElementNode] = Field(default_factory=list)


class OverlayItem(BaseModel):
    id: str
    kind: Literal["box", "circle", "arrow", "cursor", "ripple", "badge", "spotlight"]
    x: float
    y: float
    w: float | None = None
    h: float | None = None
    to_x: float | None = None
    to_y: float | None = None
    label: str | None = None
    step_number: int | None = None
    color: Literal["sky", "amber", "emerald", "rose"] = "sky"
    ttl_ms: int | None = 3500


class ActionCommand(BaseModel):
    action_id: str
    kind: Literal[
        "click",
        "double_click",
        "right_click",
        "el_press",
        "el_focus",
        "el_type",
        "move",
        "drag",
        "scroll",
        "type_text",
        "hotkey",
        "open_app",
        "open_url",
        "applescript",
        "clipboard_read",
        "clipboard_write",
        "wait",
    ]
    element_num: int | None = None
    x: float | None = None
    y: float | None = None
    to_x: float | None = None
    to_y: float | None = None
    dx: float | None = None
    dy: float | None = None
    text: str | None = None
    keys: list[str] | None = None
    app_name: str | None = None
    url: str | None = None
    script: str | None = None
    ms: int | None = None
    preview_ms: int | None = None
    verify_after: bool = True
    execution_mode: Literal["act", "background"] = "act"
    target_pid: int | None = None


class ConfirmRequest(BaseModel):
    confirm_id: str
    title: str
    reason: str
    risk: Literal["medium", "high"] = "high"
    target_rect: WireRect | None = None
    action_summary: str


class AppAuthRequest(BaseModel):
    auth_id: str
    bundle_id: str
    app_name: str
    action_summary: str
    target_rect: WireRect | None = None


class PlanStep(BaseModel):
    id: str
    title: str
    status: Literal["pending", "in_progress", "done", "failed", "skipped"] = "pending"
    detail: str | None = None
    source: str | None = None


class PlanUpdate(BaseModel):
    plan_id: str
    goal: str
    status: Literal["running", "done", "failed", "cancelled"] = "running"
    steps: list[PlanStep] = Field(default_factory=list)


class ActivityEvent(BaseModel):
    id: str
    ts_ms: int = Field(default_factory=now_ms)
    role: Literal["user", "agent", "tool", "safety", "system"]
    title: str
    detail: str | None = None
    badge: str | None = None


class HDFrameMetadata(BaseModel):
    request_id: str
    origin_x: float
    origin_y: float
    logical_w: float
    logical_h: float


class BinaryFrameType(IntEnum):
    MIC_PCM16 = 0x01
    SCREEN_JPEG = 0x02
    HD_SCREEN_JPEG = 0x03
    PTT_WAV = 0x04
    AGENT_PCM16 = 0x11


def encode_envelope(msg_type: str, epoch_id: int, payload: dict[str, Any]) -> str:
    return json.dumps(
        {
            "type": msg_type,
            "epoch_id": epoch_id,
            "ts_ms": now_ms(),
            "payload": payload,
        },
        ensure_ascii=False,
    )


def encode_binary_frame(
    frame_type: BinaryFrameType,
    epoch_id: int,
    payload: bytes,
    flags: int = 0,
) -> bytes:
    header = struct.pack(">BBH", int(frame_type), flags & 0xFF, max(0, epoch_id) & 0xFFFF)
    return header + payload


def decode_binary_frame(data: bytes) -> tuple[BinaryFrameType, int, int, bytes] | None:
    if len(data) < 4:
        return None
    raw_type, flags, epoch_id = struct.unpack(">BBH", data[:4])
    try:
        frame_type = BinaryFrameType(raw_type)
    except ValueError:
        return None
    return frame_type, flags, epoch_id, data[4:]


def decode_hd_frame(payload: bytes) -> tuple[HDFrameMetadata, bytes] | None:
    if len(payload) < 2:
        return None
    (meta_len,) = struct.unpack(">H", payload[:2])
    if len(payload) < 2 + meta_len:
        return None
    meta_json = payload[2 : 2 + meta_len].decode("utf-8")
    meta = HDFrameMetadata.model_validate_json(meta_json)
    jpeg_bytes = payload[2 + meta_len :]
    return meta, jpeg_bytes
