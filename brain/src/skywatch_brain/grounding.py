from __future__ import annotations

import asyncio
import json
import re
import uuid
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Literal

from .protocol import AXElementNode, AXWindowSnapshot, HDFrameMetadata, WireRect
from .state import SessionState


@dataclass
class GroundedTarget:
    x: float
    y: float
    rect: WireRect
    source: Literal["ax", "vision_hd", "approx"]
    confidence: float
    matched_label: str


VisionLocatorFn = Callable[[bytes, str, HDFrameMetadata], Awaitable[WireRect | None]]
RequestHDFn = Callable[[str, WireRect | None], Awaitable[None]]


def _tokenize(text: str) -> set[str]:
    cleaned = re.sub(r"[^\w\u4e00-\u9fff]+", " ", text.lower()).strip()
    if not cleaned:
        return set()
    tokens = set(cleaned.split())
    # Also include individual CJK characters for partial Chinese label matching
    cjk = re.findall(r"[\u4e00-\u9fff]", cleaned)
    tokens.update(cjk)
    return tokens


def match_ax_element(
    snapshot: AXWindowSnapshot | None,
    target: str,
    role_hint: str | None = None,
) -> tuple[AXElementNode, float] | None:
    """L1 fast grounding (<50ms, zero tokens) against macOS AXUIElement snapshot."""
    if not snapshot or not snapshot.elements or not target.strip():
        return None

    query = target.strip().lower()
    q_tokens = _tokenize(query)
    if not q_tokens:
        return None

    best_elem: AXElementNode | None = None
    best_score = 0.0

    for elem in snapshot.elements:
        if elem.frame.w < 4 or elem.frame.h < 4:
            continue

        fields = [
            (elem.title or "").strip().lower(),
            (elem.description or "").strip().lower(),
            (elem.value or "").strip().lower(),
        ]
        non_empty = [f for f in fields if f and f != "[redacted_password]"]
        if not non_empty:
            continue

        score = 0.0
        for field_text in non_empty:
            if field_text == query:
                score = max(score, 1.0)
            elif query in field_text:
                coverage = len(query) / max(len(field_text), 1)
                score = max(score, 0.80 + 0.15 * coverage)
            elif field_text in query and len(field_text) >= 2:
                coverage = len(field_text) / max(len(query), 1)
                score = max(score, 0.70 + 0.15 * coverage)
            else:
                f_tokens = _tokenize(field_text)
                if f_tokens:
                    overlap = len(q_tokens & f_tokens)
                    if overlap > 0:
                        precision = overlap / len(f_tokens)
                        recall = overlap / len(q_tokens)
                        f1 = (2 * precision * recall) / max(precision + recall, 1e-6)
                        score = max(score, 0.78 * f1)

        if score <= 0:
            continue

        # Bonus for interactive roles
        if elem.role in {
            "AXButton",
            "AXLink",
            "AXMenuItem",
            "AXTab",
            "AXTextField",
            "AXTextArea",
            "AXCheckBox",
            "AXPopUpButton",
        }:
            score += 0.06
        if role_hint and role_hint.lower() in elem.role.lower():
            score += 0.08
        if not elem.enabled:
            score -= 0.15

        if score > best_score:
            best_score = score
            best_elem = elem

    if best_elem and best_score >= 0.72:
        return best_elem, min(1.0, best_score)
    return None


def summarize_ax_tree(snapshot: AXWindowSnapshot | None, filter_text: str | None = None, limit: int = 60) -> str:
    if not snapshot:
        return "No active window Accessibility snapshot available yet."
    lines = [
        f"Active App: {snapshot.app_name} ({snapshot.bundle_id})",
        f"Window: {snapshot.window_title}",
        "Elements:",
    ]
    needle = (filter_text or "").strip().lower()
    count = 0
    for el in snapshot.elements:
        label = el.display_label
        if needle and needle not in label.lower() and needle not in el.role.lower():
            continue
        cx, cy = el.frame.center
        lines.append(
            f"- [{el.role}] \"{label}\" @ ({int(cx)}, {int(cy)}) "
            f"[{int(el.frame.x)}, {int(el.frame.y)}, {int(el.frame.w)}x{int(el.frame.h)}]"
        )
        count += 1
        if count >= limit:
            break
    if count == 0:
        lines.append("(no matching accessibility elements)")
    return "\n".join(lines)


class PrecisionGrounder:
    """Two-stage grounder: L1 AXUIElement fast path -> L2 1:1 HD / ROI vision fallback."""

    def __init__(
        self,
        state: SessionState,
        request_hd_fn: RequestHDFn,
        vision_locator_fn: VisionLocatorFn | None = None,
    ) -> None:
        self.state = state
        self.request_hd_fn = request_hd_fn
        self.vision_locator_fn = vision_locator_fn

    async def ground(
        self,
        target: str,
        approx_x: float | None = None,
        approx_y: float | None = None,
        role_hint: str | None = None,
        prefer_vision: bool = False,
    ) -> GroundedTarget | None:
        # L1: Fast AX tree match
        if not prefer_vision:
            matched = match_ax_element(self.state.latest_ax, target=target, role_hint=role_hint)
            if matched:
                elem, conf = matched
                cx, cy = elem.frame.center
                return GroundedTarget(
                    x=cx,
                    y=cy,
                    rect=elem.frame,
                    source="ax",
                    confidence=conf,
                    matched_label=elem.display_label or target,
                )

        # L2: On-demand 1:1 HD / ROI screenshot + vision model grounding
        if self.vision_locator_fn is not None:
            roi: WireRect | None = None
            if approx_x is not None and approx_y is not None:
                # 520x360 logical ROI around the live model's coarse estimate for crisp 1:1 Retina grounding
                roi_w, roi_h = 520.0, 360.0
                rx = max(0.0, min(approx_x - roi_w / 2.0, max(0.0, self.state.screen.width - roi_w)))
                ry = max(0.0, min(approx_y - roi_h / 2.0, max(0.0, self.state.screen.height - roi_h)))
                roi = WireRect(x=rx, y=ry, w=roi_w, h=roi_h)

            hd_result = await self._fetch_hd_frame(roi=roi)
            if hd_result is not None:
                meta, jpeg = hd_result
                box = await self.vision_locator_fn(jpeg, target, meta)
                if box is not None:
                    cx, cy = box.center
                    return GroundedTarget(
                        x=cx,
                        y=cy,
                        rect=box,
                        source="vision_hd",
                        confidence=0.88,
                        matched_label=target,
                    )

        # Fallback: live model's approximate normalized/logical coordinate if supplied
        if approx_x is not None and approx_y is not None:
            rect = WireRect(x=max(0.0, approx_x - 36), y=max(0.0, approx_y - 18), w=72, h=36)
            return GroundedTarget(
                x=approx_x,
                y=approx_y,
                rect=rect,
                source="approx",
                confidence=0.55,
                matched_label=target,
            )

        return None

    async def _fetch_hd_frame(
        self,
        roi: WireRect | None = None,
        timeout_s: float = 2.5,
    ) -> tuple[HDFrameMetadata, bytes] | None:
        req_id = f"hd_{uuid.uuid4().hex[:8]}"
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[tuple[HDFrameMetadata, bytes]] = loop.create_future()
        self.state.pending_hd_frames[req_id] = fut
        try:
            await self.request_hd_fn(req_id, roi)
            return await asyncio.wait_for(fut, timeout=timeout_s)
        except (TimeoutError, asyncio.CancelledError):
            self.state.pending_hd_frames.pop(req_id, None)
            return None


def parse_normalized_box_json(text: str, meta: HDFrameMetadata) -> WireRect | None:
    """Parses model output JSON `{\"found\": true, \"box_2d\": [ymin, xmin, ymax, xmax]}` (0..1000) into logical screen rect."""
    match = re.search(r"\{.*\}", text, flags=re.DOTALL)
    if not match:
        return None
    try:
        data = json.loads(match.group(0))
    except json.JSONDecodeError:
        return None

    if not data.get("found", True):
        return None
    box = data.get("box_2d")
    if not isinstance(box, list) or len(box) != 4:
        return None

    ymin, xmin, ymax, xmax = [max(0.0, min(1000.0, float(v))) for v in box]
    if xmax <= xmin or ymax <= ymin:
        return None

    x = meta.origin_x + (xmin / 1000.0) * meta.logical_w
    y = meta.origin_y + (ymin / 1000.0) * meta.logical_h
    w = ((xmax - xmin) / 1000.0) * meta.logical_w
    h = ((ymax - ymin) / 1000.0) * meta.logical_h
    return WireRect(x=x, y=y, w=max(12.0, w), h=max(12.0, h))
