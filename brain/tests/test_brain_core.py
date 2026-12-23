from __future__ import annotations

import asyncio
import json
import struct
from typing import Any

import pytest
import websockets

from skywatch_brain.config import Settings
from skywatch_brain.grounding import (
    PrecisionGrounder,
    match_ax_element,
    parse_normalized_box_json,
)
from skywatch_brain.main import BrainSession
from skywatch_brain.protocol import (
    AXElementNode,
    AXWindowSnapshot,
    BinaryFrameType,
    HDFrameMetadata,
    WireRect,
    decode_binary_frame,
    decode_hd_frame,
    encode_binary_frame,
    encode_envelope,
)
from skywatch_brain.providers.openai_realtime import upsample_pcm16_16k_to_24k
from skywatch_brain.safety import evaluate_action_safety
from skywatch_brain.state import SessionState
from skywatch_brain.tools import ToolExecutor


def _sample_ax_snapshot() -> AXWindowSnapshot:
    return AXWindowSnapshot(
        app_name="Mail",
        bundle_id="com.apple.mail",
        window_title="New Message",
        window_frame=WireRect(x=100, y=80, w=900, h=640),
        elements=[
            AXElementNode(
                id="ax_0",
                role="AXButton",
                title="Send",
                frame=WireRect(x=140, y=100, w=64, h=28),
                enabled=True,
            ),
            AXElementNode(
                id="ax_1",
                role="AXTextField",
                subrole="AXSecureTextField",
                title="Password",
                value="[REDACTED_PASSWORD]",
                frame=WireRect(x=200, y=200, w=240, h=30),
                enabled=True,
            ),
            AXElementNode(
                id="ax_2",
                role="AXButton",
                title="保存草稿",
                frame=WireRect(x=240, y=100, w=84, h=28),
                enabled=True,
            ),
            AXElementNode(
                id="ax_3",
                role="AXTextField",
                title="Subject",
                frame=WireRect(x=200, y=150, w=400, h=26),
                enabled=True,
            ),
        ],
    )


def test_binary_framing_roundtrip() -> None:
    payload = b"\x01\x02\x03\x04hello"
    encoded = encode_binary_frame(BinaryFrameType.SCREEN_JPEG, epoch_id=42, payload=payload, flags=3)
    decoded = decode_binary_frame(encoded)
    assert decoded is not None
    ftype, flags, epoch_id, out = decoded
    assert ftype == BinaryFrameType.SCREEN_JPEG
    assert flags == 3
    assert epoch_id == 42
    assert out == payload


def test_hd_frame_decode() -> None:
    meta = HDFrameMetadata(request_id="hd_1", origin_x=200, origin_y=150, logical_w=500, logical_h=300)
    meta_bytes = meta.model_dump_json().encode("utf-8")
    jpeg = b"\xff\xd8\xff\xe0fakejpeg"
    payload = struct.pack(">H", len(meta_bytes)) + meta_bytes + jpeg
    decoded = decode_hd_frame(payload)
    assert decoded is not None
    out_meta, out_jpeg = decoded
    assert out_meta == meta
    assert out_jpeg == jpeg


def test_l1_ax_grounding_english_and_chinese() -> None:
    snap = _sample_ax_snapshot()

    hit_en = match_ax_element(snap, "Send")
    assert hit_en is not None
    elem, score = hit_en
    assert elem.id == "ax_0"
    assert score >= 0.95

    hit_zh = match_ax_element(snap, "保存")
    assert hit_zh is not None
    elem_zh, _ = hit_zh
    assert elem_zh.id == "ax_2"


def test_l2_normalized_roi_mapping() -> None:
    meta = HDFrameMetadata(request_id="hd_2", origin_x=400, origin_y=200, logical_w=500, logical_h=400)
    rect = parse_normalized_box_json('```json\n{"found": true, "box_2d": [250, 200, 500, 600]}\n```', meta)
    assert rect is not None
    assert rect.x == pytest.approx(500.0)
    assert rect.y == pytest.approx(300.0)
    assert rect.w == pytest.approx(200.0)
    assert rect.h == pytest.approx(100.0)


def test_safety_policy_blocks_high_risk_and_allows_benign() -> None:
    snap = _sample_ax_snapshot()

    send_click = evaluate_action_safety("click", target_label="Send", ax_snapshot=snap)
    assert send_click.risk == "high"
    assert send_click.requires_confirm is True

    rm_cmd = evaluate_action_safety("type_text", text="rm -rf ~/Desktop/test", ax_snapshot=snap)
    assert rm_cmd.risk == "high"
    assert rm_cmd.requires_confirm is True

    mail_hotkey = evaluate_action_safety("hotkey", keys=["cmd", "return"], ax_snapshot=snap)
    assert mail_hotkey.risk == "high"
    assert mail_hotkey.requires_confirm is True

    benign = evaluate_action_safety("click", target_label="Subject", ax_snapshot=snap)
    assert benign.risk == "low"
    assert benign.requires_confirm is False


def test_pcm_upsampler_16k_to_24k() -> None:
    # 160 samples (10ms at 16kHz) -> 240 samples (10ms at 24kHz)
    samples = struct.pack("<160h", *[i * 100 for i in range(160)])
    out = upsample_pcm16_16k_to_24k(samples)
    assert len(out) == 240 * 2


@pytest.mark.asyncio
async def test_guide_mode_allows_overlay_and_blocks_click() -> None:
    state = SessionState(mode="guide", latest_ax=_sample_ax_snapshot())
    sent: list[tuple[str, dict[str, Any]]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent.append((msg_type, payload))

    async def fake_req_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_req_hd)
    executor = ToolExecutor(state=state, grounder=grounder, send_control=fake_send)

    ov_res = await executor.execute("overlay_highlight", {"target": "Subject", "label": "Type here"}, epoch_id=1)
    assert ov_res["ok"] is True
    assert ov_res["source"] == "ax"
    assert any(m == "overlay.draw" for m, _ in sent)

    click_res = await executor.execute("click_target", {"target": "Subject"}, epoch_id=1)
    assert click_res["ok"] is False
    assert click_res["error"] == "blocked_in_guide_mode"


@pytest.mark.asyncio
async def test_epoch_staleness_guard_and_confirm_flow() -> None:
    state = SessionState(mode="act", latest_ax=_sample_ax_snapshot())
    sent: list[tuple[str, dict[str, Any]]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent.append((msg_type, payload))
        if msg_type == "confirm.request":
            # Simulate user declining
            state.resolve_confirm(payload["confirm_id"], False)

    async def fake_req_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_req_hd)
    executor = ToolExecutor(state=state, grounder=grounder, send_control=fake_send)

    # High-risk click ("Send") triggers confirm.request and aborts when declined
    declined = await executor.execute("click_target", {"target": "Send"}, epoch_id=1)
    assert declined["ok"] is False
    assert declined["error"] == "user_declined_confirmation"
    assert any(m == "confirm.request" for m, _ in sent)

    # Bump epoch -> old epoch_id=1 is rejected immediately
    state.bump_epoch(reason="esc")
    stale = await executor.execute("click_target", {"target": "Subject"}, epoch_id=1)
    assert stale["ok"] is False
    assert stale["error"] == "stale_epoch"


@pytest.mark.asyncio
async def test_websocket_e2e_demo_overlay_flow() -> None:
    settings = Settings(
        gemini_api_key="",
        openai_api_key="",
        skywatch_host="127.0.0.1",
        skywatch_port=0,
        skywatch_token="testtoken123",
    )

    async def handler(ws: Any) -> None:
        session = BrainSession(ws, settings)
        await session.run()

    async with websockets.serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        async with websockets.connect(f"ws://127.0.0.1:{port}/ws?token=testtoken123") as client:
            await client.send(
                encode_envelope(
                    "session.hello",
                    1,
                    {
                        "screen": {"width": 1728, "height": 1117, "scale": 2.0},
                        "provider": "gemini",
                        "mode": "guide",
                        "pacing": "balanced",
                    },
                )
            )
            await client.send(encode_envelope("ax.snapshot", 1, _sample_ax_snapshot().model_dump()))
            await client.send(encode_envelope("user.text", 2, {"text": "highlight 保存草稿"}))

            received_types: list[str] = []
            overlay_payload: dict[str, Any] | None = None
            for _ in range(10):
                raw = await asyncio.wait_for(client.recv(), timeout=2.0)
                msg = json.loads(raw)
                received_types.append(msg["type"])
                if msg["type"] == "overlay.draw":
                    overlay_payload = msg["payload"]
                    break

            assert "session.ready" in received_types
            assert overlay_payload is not None
            assert overlay_payload["items"][0]["kind"] == "box"
            assert overlay_payload["items"][0]["x"] == pytest.approx(240.0)
