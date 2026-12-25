from __future__ import annotations

from collections.abc import AsyncIterator
from typing import Any

import pytest

from skywatch_brain.config import Settings
from skywatch_brain.dsl import IncrementalLineParser, parse_command_line
from skywatch_brain.grounding import PrecisionGrounder
from skywatch_brain.instant import match_instant_command
from skywatch_brain.protocol import AXElementNode, AXWindowSnapshot, WireRect
from skywatch_brain.state import SessionState
from skywatch_brain.streaming_engine import StreamingCUAEngine


def _ax_snapshot() -> AXWindowSnapshot:
    return AXWindowSnapshot(
        app_name="移动办公",
        bundle_id="com.moa.app",
        window_title="消息",
        elements=[
            AXElementNode(
                id="#1",
                num=1,
                role="AXSearchField",
                title="搜索联系人",
                frame=WireRect(x=120, y=90, w=220, h=30),
                enabled=True,
            ),
            AXElementNode(
                id="#2",
                num=2,
                role="AXButton",
                title="发送",
                frame=WireRect(x=820, y=680, w=70, h=32),
                enabled=True,
            ),
        ],
    )


def test_incremental_dsl_parser_handles_think_and_multiline_bursts() -> None:
    parser = IncrementalLineParser()
    chunks = [
        "<think>\nclick 10 20\n</think>\n",
        '- open "移动办公"\n',
        'type #1 "王子叶"\n',
        'box #2 "点击发送"\n',
        'done "已定位到联系人"',
    ]
    emitted = []
    for ch in chunks:
        emitted.extend(parser.feed(ch))
    emitted.extend(parser.flush())

    verbs = [c.verb for c in emitted]
    assert verbs == ["open", "el_type", "box", "done"]
    assert emitted[0].args["target"] == "移动办公"
    assert emitted[1].args == {"num": 1, "text": "王子叶"}
    assert emitted[2].args == {"num": 2, "label": "点击发送"}


def test_parse_command_line_coords_and_shortcuts() -> None:
    c1 = parse_command_line("click 500 250 right")
    assert c1 is not None and c1.verb == "click" and c1.args["button"] == "right"

    c2 = parse_command_line("press cmd+shift+t")
    assert c2 is not None and c2.verb == "press" and c2.args["keys"] == ["cmd", "shift", "t"]

    c3 = parse_command_line("inspect 100 200 300 200")
    assert c3 is not None and c3.verb == "inspect" and c3.args["w"] == 300.0


def test_instant_commands_match_simple_and_skip_multistep() -> None:
    c_scroll = match_instant_command("往下滚")
    assert c_scroll is not None and c_scroll[0].verb == "scroll"

    c_open = match_instant_command("打开移动办公")
    assert c_open is not None and c_open[0].verb == "open" and c_open[0].args["target"] == "移动办公"

    # Multi-step task MUST NOT be captured by instant open!
    assert match_instant_command("打开移动办公给王子叶发一条消息") is None


@pytest.mark.asyncio
async def test_streaming_engine_executes_lines_and_blocks_send_for_confirm() -> None:
    settings = Settings(openai_api_key="sk-fake", gemini_api_key="")
    state = SessionState(mode="act", provider="openai", latest_ax=_ax_snapshot())
    executed: list[dict[str, Any]] = []
    confirms: list[dict[str, Any]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        if msg_type == "action.execute":
            executed.append(payload)
            state.resolve_action(payload["action_id"], {"ok": True, "ui_changed": True})
        elif msg_type == "confirm.request":
            confirms.append(payload)
            # Decline sending message to verify safety gate stops cleanly!
            state.resolve_confirm(payload["confirm_id"], False)

    async def fake_hd(req_id: str, roi: WireRect | None) -> None:
        return

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_hd)
    engine = StreamingCUAEngine(settings=settings, state=state, grounder=grounder, send_control=fake_send)

    async def fake_stream(sys_p: str, user_p: str, jpeg: bytes | None) -> AsyncIterator[str]:
        yield 'type #1 "王子叶"\n'
        yield "press #2\n"

    engine._stream_model_text = fake_stream  # type: ignore[method-assign]

    res = await engine.run_request("在移动办公找王子叶发你好", epoch_id=1)
    assert res["ok"] is False
    assert len(executed) == 1
    assert executed[0]["kind"] == "el_type"
    assert executed[0]["element_num"] == 1
    # Press #2 ("发送") MUST trigger Confirm card and be blocked when declined!
    assert len(confirms) == 1


@pytest.mark.asyncio
async def test_ptt_wav_syncs_swift_epoch_id_without_stale_epoch(monkeypatch: pytest.MonkeyPatch) -> None:
    """Regression test: Swift bumps epoch_id twice across start/stop PTT (1 -> 3).
    Brain MUST sync to epoch_id=3 before emitting action.execute so Swift never rejects with stale_epoch.
    """
    import asyncio
    import json

    import websockets

    from skywatch_brain import main as main_mod
    from skywatch_brain.protocol import BinaryFrameType, encode_binary_frame, encode_envelope

    async def fake_stt(wav: bytes, settings: Settings, language: str = "zh") -> str:
        return "打开移动办公"

    monkeypatch.setattr(main_mod, "transcribe_ptt_wav", fake_stt)

    cfg = Settings(openai_api_key="sk-fake", gemini_api_key="", skywatch_token="tok", skywatch_require_app_auth=False)

    async def handler(ws: Any) -> None:
        session = main_mod.BrainSession(ws, cfg)
        await session.run()

    async with websockets.serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        async with websockets.connect(f"ws://127.0.0.1:{port}/ws?token=tok") as client:
            await client.send(
                encode_envelope(
                    "session.hello",
                    1,
                    {"screen": {"width": 1728, "height": 1117, "scale": 2.0}, "provider": "openai", "mode": "act", "pacing": "balanced"},
                )
            )
            # Simulate Swift bumping epoch_id to 3 on PTT start+stop
            await client.send(encode_binary_frame(BinaryFrameType.PTT_WAV, epoch_id=3, payload=b"RIFFfakewav"))

            action_env = None
            for _ in range(10):
                raw = await asyncio.wait_for(client.recv(), timeout=2.0)
                env = json.loads(raw)
                if env["type"] == "action.execute":
                    action_env = env
                    break

            assert action_env is not None
            assert action_env["epoch_id"] == 3
            assert action_env["payload"]["kind"] == "open_app"
            assert action_env["payload"]["app_name"] == "移动办公"


@pytest.mark.asyncio
async def test_multimonitor_active_window_switches_capture_and_maps_secondary_coords() -> None:
    """When target app (e.g. 移动办公) opens on Screen 1 (x=1920..3840), engine fetches Screen 1
    and maps normalized click (500, 500) -> global (2880, 540) on Screen 1.
    """
    from skywatch_brain.protocol import DisplayDescriptor, HDFrameMetadata

    settings = Settings(openai_api_key="sk-fake", gemini_api_key="")
    state = SessionState(
        mode="act",
        provider="openai",
        displays=[
            DisplayDescriptor(id=1, x=0, y=0, width=1920, height=1080, scale=2.0, is_primary=True),
            DisplayDescriptor(id=2, x=1920, y=0, width=1920, height=1080, scale=1.0, is_primary=False),
        ],
        active_capture_rect=WireRect(x=0, y=0, w=1920, h=1080),
        latest_ax=AXWindowSnapshot(
            app_name="移动办公",
            bundle_id="com.moa",
            window_title="消息",
            window_frame=WireRect(x=2089, y=205, w=1024, h=768),
            elements=[],
        ),
    )

    requested_rois: list[WireRect | None] = []
    executed: list[dict[str, Any]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        if msg_type == "action.execute":
            executed.append(payload)
            state.resolve_action(payload["action_id"], {"ok": True, "ui_changed": True})

    async def fake_hd(req_id: str, roi: WireRect | None) -> None:
        requested_rois.append(roi)
        assert roi is not None
        meta = HDFrameMetadata(request_id=req_id, origin_x=roi.x, origin_y=roi.y, logical_w=roi.w, logical_h=roi.h)
        state.resolve_hd_frame(meta, b"fakejpeg")

    grounder = PrecisionGrounder(state=state, request_hd_fn=fake_hd)
    engine = StreamingCUAEngine(settings=settings, state=state, grounder=grounder, send_control=fake_send)

    async def fake_stream(sys_p: str, user_p: str, jpeg: bytes | None) -> AsyncIterator[str]:
        yield "click 500 500\n"
        yield 'done "clicked on screen 1"\n'

    engine._stream_model_text = fake_stream  # type: ignore[method-assign]

    res = await engine.run_request("点一下移动办公中间", epoch_id=1)
    assert res["ok"] is True
    assert len(requested_rois) == 1
    assert requested_rois[0] == WireRect(x=1920, y=0, w=1920, h=1080)
    assert len(executed) == 1
    assert executed[0]["x"] == pytest.approx(2880.0)
    assert executed[0]["y"] == pytest.approx(540.0)
