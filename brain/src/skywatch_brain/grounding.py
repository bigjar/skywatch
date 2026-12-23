from __future__ import annotations

import asyncio
import io
import json
import re
import uuid
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Literal

from PIL import Image, ImageDraw

from .protocol import AXElementNode, AXWindowSnapshot, HDFrameMetadata, WireRect
from .state import SessionState


@dataclass
class GroundedTarget:
    x: float
    y: float
    rect: WireRect
    source: Literal["ax", "som", "vision_hd", "approx"]
    confidence: float
    matched_label: str


# Vision locator returns either a matched SoM ID (int) or a raw normalized WireRect
VisionLocatorFn = Callable[
    [bytes, str, HDFrameMetadata, str],
    Awaitable[tuple[int | None, WireRect | None]],
]
RequestHDFn = Callable[[str, WireRect | None], Awaitable[None]]


def _tokenize(text: str) -> set[str]:
    cleaned = re.sub(r"[^\w\u4e00-\u9fff]+", " ", text.lower()).strip()
    if not cleaned:
        return set()
    tokens = set(cleaned.split())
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


def render_som_image(
    jpeg_bytes: bytes,
    meta: HDFrameMetadata,
    snapshot: AXWindowSnapshot | None,
    max_marks: int = 45,
) -> tuple[bytes, dict[int, AXElementNode], str]:
    """Overlays crisp Set-of-Mark (SoM) numbered tags [1]..[N] on HD/ROI frame for visible AX elements."""
    if not snapshot or not snapshot.elements or meta.logical_w <= 0 or meta.logical_h <= 0:
        return jpeg_bytes, {}, ""

    try:
        img = Image.open(io.BytesIO(jpeg_bytes)).convert("RGB")
    except Exception:
        return jpeg_bytes, {}, ""

    img_w, img_h = img.size
    scale_x = img_w / meta.logical_w
    scale_y = img_h / meta.logical_h
    draw = ImageDraw.Draw(img)

    catalog: dict[int, AXElementNode] = {}
    legend_lines: list[str] = []
    mark_id = 1

    palette = [
        (56, 189, 248),   # sky
        (52, 211, 153),   # emerald
        (251, 191, 36),   # amber
        (244, 114, 182),  # rose
    ]

    for elem in snapshot.elements:
        if mark_id > max_marks:
            break
        if elem.frame.w < 8 or elem.frame.h < 8:
            continue

        # Project logical global coordinates into captured image pixels
        x0 = (elem.frame.x - meta.origin_x) * scale_x
        y0 = (elem.frame.y - meta.origin_y) * scale_y
        x1 = x0 + elem.frame.w * scale_x
        y1 = y0 + elem.frame.h * scale_y

        if x1 <= 4 or y1 <= 4 or x0 >= img_w - 4 or y0 >= img_h - 4:
            continue

        cx0 = max(1, int(x0))
        cy0 = max(1, int(y0))
        cx1 = min(img_w - 2, int(x1))
        cy1 = min(img_h - 2, int(y1))
        if cx1 - cx0 < 6 or cy1 - cy0 < 6:
            continue

        color = palette[(mark_id - 1) % len(palette)]
        draw.rectangle([cx0, cy0, cx1, cy1], outline=color, width=2)

        tag_text = str(mark_id)
        tag_w = 10 + 7 * len(tag_text)
        tag_h = 16
        tx0 = cx0
        ty0 = max(0, cy0 - tag_h)
        draw.rectangle([tx0, ty0, tx0 + tag_w, ty0 + tag_h], fill=color)
        draw.text((tx0 + 4, ty0 + 2), tag_text, fill=(10, 12, 18))

        catalog[mark_id] = elem
        label = elem.display_label or elem.role
        legend_lines.append(f"[{mark_id}] {elem.role}: {label[:60]}")
        mark_id += 1

    if not catalog:
        return jpeg_bytes, {}, ""

    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=88)
    return buf.getvalue(), catalog, "\n".join(legend_lines)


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
    """Two-stage grounder: L1 AX fast path -> L2 Set-of-Mark + 1:1 HD / ROI vision fallback."""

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
        # L1: Fast AX tree match (<50ms, zero tokens)
        if not prefer_vision:
            matched = match_ax_element(self.state.latest_ax, target=target, role_hint=role_hint)
            if matched:
                elem, conf = matched
                cx, cy = elem.frame.center
                self.state.metrics.ax_hits += 1
                return GroundedTarget(
                    x=cx,
                    y=cy,
                    rect=elem.frame,
                    source="ax",
                    confidence=conf,
                    matched_label=elem.display_label or target,
                )

        # L2: On-demand 1:1 HD / ROI screenshot + Set-of-Mark + Vision grounding
        if self.vision_locator_fn is not None:
            roi: WireRect | None = None
            if approx_x is not None and approx_y is not None:
                roi_w, roi_h = 560.0, 380.0
                rx = max(0.0, approx_x - roi_w / 2.0)
                ry = max(0.0, approx_y - roi_h / 2.0)
                roi = WireRect(x=rx, y=ry, w=roi_w, h=roi_h)

            hd_result = await self._fetch_hd_frame(roi=roi)
            if hd_result is not None:
                meta, raw_jpeg = hd_result
                som_jpeg, catalog, legend = render_som_image(raw_jpeg, meta, self.state.latest_ax)
                som_id, box = await self.vision_locator_fn(som_jpeg, target, meta, legend)

                if som_id is not None and som_id in catalog:
                    elem = catalog[som_id]
                    cx, cy = elem.frame.center
                    self.state.metrics.som_hits += 1
                    return GroundedTarget(
                        x=cx,
                        y=cy,
                        rect=elem.frame,
                        source="som",
                        confidence=0.94,
                        matched_label=elem.display_label or target,
                    )

                if box is not None:
                    cx, cy = box.center
                    self.state.metrics.vision_hits += 1
                    return GroundedTarget(
                        x=cx,
                        y=cy,
                        rect=box,
                        source="vision_hd",
                        confidence=0.86,
                        matched_label=target,
                    )

        # Fallback: coarse approximate coordinates supplied by live model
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


def parse_som_or_box_json(text: str, meta: HDFrameMetadata) -> tuple[int | None, WireRect | None]:
    """Parses Vision output JSON containing either `som_id` or `box_2d` ([ymin, xmin, ymax, xmax] in 0..1000)."""
    match = re.search(r"\{.*\}", text, flags=re.DOTALL)
    if not match:
        return None, None
    try:
        data = json.loads(match.group(0))
    except json.JSONDecodeError:
        return None, None

    if not data.get("found", True):
        return None, None

    raw_som = data.get("som_id")
    if isinstance(raw_som, int) and raw_som > 0:
        return raw_som, None

    box = data.get("box_2d")
    if not isinstance(box, list) or len(box) != 4:
        return None, None

    ymin, xmin, ymax, xmax = [max(0.0, min(1000.0, float(v))) for v in box]
    if xmax <= xmin or ymax <= ymin:
        return None, None

    x = meta.origin_x + (xmin / 1000.0) * meta.logical_w
    y = meta.origin_y + (ymin / 1000.0) * meta.logical_h
    w = ((xmax - xmin) / 1000.0) * meta.logical_w
    h = ((ymax - ymin) / 1000.0) * meta.logical_h
    return None, WireRect(x=x, y=y, w=max(12.0, w), h=max(12.0, h))


def parse_normalized_box_json(text: str, meta: HDFrameMetadata) -> WireRect | None:
    """Backward-compatible wrapper returning only the parsed WireRect."""
    _, rect = parse_som_or_box_json(text, meta)
    return rect
