from __future__ import annotations

import asyncio
import io
import json
import struct
from pathlib import Path
from typing import Any

import pytest
import websockets
from PIL import Image

from skywatch_brain.config import Settings
from skywatch_brain.grounding import (
    PrecisionGrounder,
    match_ax_element,
    parse_normalized_box_json,
    parse_som_or_box_json,
    render_som_image,
)
from skywatch_brain.main import BrainSession
from skywatch_brain.planner import TaskPlanner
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
from skywatch_brain.providers.openai_realtime import (
    OpenAIRealtimeProvider,
    upsample_pcm16_16k_to_24k,
)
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


def _blank_jpeg(w: int = 800, h: int = 600) -> bytes:
    img = Image.new("RGB", (w, h), color=(30, 34, 42))
    buf = io.BytesIO()
    img.save(buf, format="JPEG")
    return buf.getvalue()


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


def test_l2_som_rendering_and_parsing() -> None:
    snap = _sample_ax_snapshot()
    meta = HDFrameMetadata(request_id="hd_som", origin_x=0, origin_y=0, logical_w=1000, logical_h=750)
    som_jpeg, catalog, legend = render_som_image(_blank_jpeg(1000, 750), meta, snap)

    assert len(som_jpeg) > 100
    assert len(catalog) == 4
    assert "[1] AXButton: Send" in legend

    som_id, box = parse_som_or_box_json('{"found": true, "som_id": 3}', meta)
    assert som_id == 3
    assert box is None
    assert catalog[3].title == "保存草稿"


def test_l2_normalized_roi_mapping() -> None:
    meta = HDFrameMetadata(request_id="hd_2", origin_x=400, origin_y=200, logical_w=500, logical_h=400)
    rect = parse_normalized_box_json('```json\n{"found": true, "box_2d": [250, 200, 500, 600]}\n```', meta)
    assert rect is not None
    assert rect.x == pytest.approx(500.0)
    assert rect.y == pytest.approx(300.0)
    assert rect.w == pytest.approx(200.0)
    assert rect.h == pytest.approx(100.0)


def test_safety_policy_covers_gui_shell_applescript_and_urls() -> None:
    snap = _sample_ax_snapshot()

    assert evaluate_action_safety("click", target_label="Send", ax_snapshot=snap).requires_confirm is True
    assert evaluate_action_safety("type_text", text="rm -rf ~/Desktop/test", ax_snapshot=snap).requires_confirm is True
    assert evaluate_action_safety("hotkey", keys=["cmd", "return"], ax_snapshot=snap).requires_confirm is True
    assert evaluate_action_safety("applescript", script='do shell script "rm -rf /tmp/x"').requires_confirm is True
    assert evaluate_action_safety("open_url", url="file:///etc/passwd").requires_confirm is True

    assert evaluate_action_safety("open_url", url="https://openai.com").requires_confirm is False
    assert evaluate_action_safety("click", target_label="Subject", ax_snapshot=snap).requires_confirm is False


def test_pcm_upsampler_16k_to_24k() -> None:
    samples = struct.pack("<160h", *[i * 100 for i in range(160)])
    out = upsample_pcm16_16k_to_24k(samples)
    assert len(out) == 240 * 2


def test_settings_redaction_and_env_persistence(tmp_path: Path) -> None:
    cfg = Settings(gemini_api_key="", openai_api_key="")
    needs_reconnect = cfg.apply_update(
        {
            "gemini_api_key": "AIzaSyTestSecretKey9999",
            "default_provider": "gemini",
            "privacy_blocked_apps": ["com.1password.1password"],
        },
        persist=False,
    )
    assert needs_reconnect is True
    env_out = tmp_path / ".env"
    cfg.save_env_file(env_out)
    assert "GEMINI_API_KEY=AIzaSyTestSecretKey9999" in env_out.read_text(encoding="utf-8")

    redacted = cfg.to_redacted_dict("/tmp/audit.jsonl")
    assert redacted["has_gemini_key"] is True
    assert redacted["gemini_key_hint"] == "AIza••••9999"
    assert redacted["has_openai_key"] is False


@pytest.mark.asyncio
async def test_openai_realtime_sliding_window_prunes_old_screen_frames() -> None:
    cfg = Settings(openai_api_key="sk-test")
    provider = OpenAIRealtimeProvider(cfg)
    sent_messages: list[dict[str, Any]] = []

    class DummyWS:
        async def send(self, raw: str) -> None:
            sent_messages.append(json.loads(raw))

    provider._ws = DummyWS()
    jpeg = _blank_jpeg(320, 200)

    await provider._attach_screen_context_pruned(jpeg)
    await provider._attach_screen_context_pruned(jpeg)
    await provider._attach_screen_context_pruned(jpeg)

    creates = [m for m in sent_messages if m["type"] == "conversation.item.create"]
    deletes = [m for m in sent_messages if m["type"] == "conversation.item.delete"]
    assert len(creates) == 3
    assert len(deletes) == 1
    assert deletes[0]["item_id"] == creates[0]["item"]["id"]


@pytest.mark.asyncio
async def test_guide_mode_allows_spotlight_and_blocks_click() -> None:
    state = SessionState(mode="guide", latest_ax=_sample_ax_snapshot())
    sent: list[tuple[str, dict[str, Any]]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent.append((msg_type, payload))

    async def fake_req_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_req_hd)
    executor = ToolExecutor(state=state, grounder=grounder, send_control=fake_send)

    spot_res = await executor.execute(
        "overlay_spotlight",
        {"target": "Subject", "label": "Type subject here", "step_number": 1},
        epoch_id=1,
    )
    assert spot_res["ok"] is True
    assert spot_res["source"] == "ax"
    assert state.metrics.ax_hits == 1
    assert any(m == "overlay.draw" for m, _ in sent)

    click_res = await executor.execute("click_target", {"target": "Subject"}, epoch_id=1)
    assert click_res["ok"] is False
    assert click_res["error"] == "blocked_in_guide_mode"


@pytest.mark.asyncio
async def test_closed_loop_post_ax_and_epoch_staleness() -> None:
    state = SessionState(mode="act", latest_ax=_sample_ax_snapshot())
    sent: list[tuple[str, dict[str, Any]]] = []

    updated_ax = AXWindowSnapshot(app_name="Notes", bundle_id="com.apple.Notes", window_title="All iCloud", elements=[])

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent.append((msg_type, payload))
        if msg_type == "action.execute":
            state.resolve_action(
                payload["action_id"],
                {"ok": True, "ui_changed": True, "post_ax": updated_ax.model_dump()},
            )

    async def fake_req_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_req_hd)
    executor = ToolExecutor(state=state, grounder=grounder, send_control=fake_send)

    res = await executor.execute("open_app", {"app_name": "Notes"}, epoch_id=1)
    assert res["ok"] is True
    assert res["ui_changed"] is True
    assert res["active_app"] == "Notes"
    assert state.latest_ax is not None and state.latest_ax.app_name == "Notes"

    state.bump_epoch(reason="esc")
    stale = await executor.execute("open_app", {"app_name": "Safari"}, epoch_id=1)
    assert stale["ok"] is False
    assert stale["error"] == "stale_epoch"


@pytest.mark.asyncio
async def test_slow_brain_planner_streams_plan_updates_and_executes() -> None:
    state = SessionState(mode="guide", latest_ax=_sample_ax_snapshot())
    plan_updates: list[dict[str, Any]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        if msg_type == "plan.update":
            plan_updates.append(payload)

    async def fake_gen(prompt: str, jpeg: bytes | None) -> str:
        return json.dumps(
            {
                "goal": "Guide email draft",
                "steps": [
                    {"id": "1", "title": "Highlight Subject", "tool": "overlay_highlight", "args": {"target": "Subject"}},
                    {"id": "2", "title": "Circle Save Draft", "tool": "overlay_circle", "args": {"target": "保存草稿"}},
                ],
            }
        )

    async def fake_req_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_req_hd)
    executor = ToolExecutor(state=state, grounder=grounder, send_control=fake_send)
    planner = TaskPlanner(state=state, generate_plan_fn=fake_gen, run_tool_fn=executor.execute, send_control=fake_send)

    out = await planner.plan_and_execute("Show me how to draft an email", epoch_id=1)
    assert out["ok"] is True
    assert out["completed_steps"] == 2
    assert len(plan_updates) >= 3
    assert plan_updates[-1]["status"] == "done"


@pytest.mark.asyncio
async def test_websocket_e2e_demo_spotlight_and_settings_flow() -> None:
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
                        "displays": [],
                        "provider": "gemini",
                        "mode": "guide",
                        "pacing": "balanced",
                        "planner_enabled": True,
                    },
                )
            )
            await client.send(encode_envelope("ax.snapshot", 1, _sample_ax_snapshot().model_dump()))
            await client.send(encode_envelope("user.text", 2, {"text": "spotlight 保存草稿"}))

            received_types: list[str] = []
            overlay_payload: dict[str, Any] | None = None
            for _ in range(12):
                raw = await asyncio.wait_for(client.recv(), timeout=2.0)
                msg = json.loads(raw)
                received_types.append(msg["type"])
                if msg["type"] == "overlay.draw":
                    overlay_payload = msg["payload"]
                    break

            assert "session.ready" in received_types
            assert "settings.state" in received_types
            assert overlay_payload is not None
            kinds = [item["kind"] for item in overlay_payload["items"]]
            assert "spotlight" in kinds
            assert "box" in kinds
