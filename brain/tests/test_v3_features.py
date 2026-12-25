"""Comprehensive v3.0 tests: Background mode, Per-App Whitelist, Ollama/Whisper, and MCP Server."""

from __future__ import annotations

import asyncio
import json
import socket
from pathlib import Path
from typing import Any

import httpx
import pytest
from websockets.asyncio.client import connect

from skywatch_brain.app_policy import AppPermissionStore
from skywatch_brain.config import Settings
from skywatch_brain.grounding import PrecisionGrounder
from skywatch_brain.main import run_server
from skywatch_brain.mcp_server import SkywatchControlClient, SkywatchMCPServer
from skywatch_brain.protocol import AXElementNode, AXWindowSnapshot, WireRect
from skywatch_brain.state import SessionState
from skywatch_brain.streaming_engine import StreamingCUAEngine
from skywatch_brain.stt import is_loopback_url, transcribe_local_whisper, transcribe_ptt_wav


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _sample_ax(bundle_id: str = "com.apple.Notes", app_name: str = "备忘录", pid: int = 4321) -> AXWindowSnapshot:
    return AXWindowSnapshot(
        app_name=app_name,
        bundle_id=bundle_id,
        pid=pid,
        window_title="Notes",
        window_frame=WireRect(x=100, y=100, w=800, h=600),
        elements=[
            AXElementNode(
                id="#1",
                num=1,
                role="AXButton",
                title="新建备忘录",
                frame=WireRect(x=140, y=140, w=80, h=30),
            ),
            AXElementNode(
                id="#2",
                num=2,
                role="AXTextArea",
                title="正文",
                frame=WireRect(x=200, y=220, w=500, h=300),
            ),
        ],
    )


# MARK: - 1. Per-App Authorization Policy Store


def test_app_permission_store_persistence_and_allow_once(tmp_path: Path) -> None:
    p = tmp_path / "app_permissions.json"
    store = AppPermissionStore(path=p)

    assert store.check("com.moa", "移动办公") == "ask"

    # allow_once is session-only, NOT persisted to disk
    store.record_decision("com.moa", "移动办公", "allow_once")
    assert store.check("com.moa", "移动办公") == "allowed"
    assert not p.exists()

    # always_allow & guide_only persist across reloads
    store.record_decision("com.apple.Notes", "备忘录", "always_allow")
    store.record_decision("com.tencent.xinWeChat", "微信", "guide_only")
    assert p.exists()

    reloaded = AppPermissionStore(path=p)
    assert reloaded.check("com.moa", "移动办公") == "ask"
    assert reloaded.check("com.apple.Notes", "备忘录") == "allowed"
    assert reloaded.check("com.tencent.xinWeChat", "微信") == "guide_only"

    # Removal resets back to ask
    assert reloaded.remove("com.tencent.xinWeChat") is True
    assert reloaded.check("com.tencent.xinWeChat", "微信") == "ask"


# MARK: - 2. Background Mode & Per-App Auth Interactive Round-Trip


@pytest.mark.asyncio
async def test_background_mode_and_per_app_auth_gate(tmp_path: Path) -> None:
    policy = AppPermissionStore(path=tmp_path / "perms.json")
    settings = Settings(
        gemini_api_key="",
        openai_api_key="",
        skywatch_require_app_auth=True,
    )
    state = SessionState(mode="background", latest_ax=_sample_ax(bundle_id="com.apple.Notes", pid=7788))
    sent_events: list[tuple[str, dict[str, Any]]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent_events.append((msg_type, payload))
        if msg_type == "app_auth.request":
            # User clicks "始终允许"
            state.resolve_app_auth(payload["auth_id"], "always_allow")
        elif msg_type == "action.execute":
            state.resolve_action(
                payload["action_id"],
                {
                    "action_id": payload["action_id"],
                    "ok": True,
                    "ui_changed": True,
                    "output": "ax-press:pid=7788",
                    "post_ax": _sample_ax(bundle_id="com.apple.Notes", pid=7788).model_dump(),
                },
            )

    async def noop_hd(_req_id: str, _roi: WireRect | None) -> None:
        return None

    grounder = PrecisionGrounder(state=state, request_hd_fn=noop_hd)
    engine = StreamingCUAEngine(
        settings=settings,
        state=state,
        grounder=grounder,
        send_control=fake_send,
        app_policy=policy,
    )

    try:
        res = await engine.run_dsl_lines('press #1\ntype #2 "hello"', epoch_id=state.epoch_id)
        assert res["ok"] is True

        # Only ONE app_auth.request should fire because user selected always_allow
        auth_reqs = [p for t, p in sent_events if t == "app_auth.request"]
        assert len(auth_reqs) == 1
        assert auth_reqs[0]["bundle_id"] == "com.apple.Notes"

        # Executed actions must carry execution_mode="background" and target_pid=7788
        exec_cmds = [p for t, p in sent_events if t == "action.execute"]
        assert len(exec_cmds) == 2
        assert exec_cmds[0]["execution_mode"] == "background"
        assert exec_cmds[0]["target_pid"] == 7788
        assert exec_cmds[0]["kind"] == "el_press"
        assert exec_cmds[1]["kind"] == "el_type"

        # Now mark another app as guide_only and verify mutation is blocked
        policy.record_decision("com.bank.app", "Bank", "guide_only")
        state.latest_ax = _sample_ax(bundle_id="com.bank.app", app_name="Bank", pid=9900)
        res_blocked = await engine.run_dsl_lines("press #1", epoch_id=state.epoch_id)
        assert res_blocked["ok"] is False
        assert res_blocked["error"] == "app_guide_only:Bank"
    finally:
        await engine.aclose()


# MARK: - 3. Local Ollama Vision SSE + Local Whisper Loopback Privacy


def test_loopback_url_guard() -> None:
    assert is_loopback_url("http://127.0.0.1:8178/v1/audio/transcriptions") is True
    assert is_loopback_url("http://localhost:11434/v1") is True
    assert is_loopback_url("http://[::1]:8178/transcribe") is True
    assert is_loopback_url("https://api.example.com/v1/audio/transcriptions") is False
    assert is_loopback_url("http://192.168.1.10:8178/v1/audio/transcriptions") is False
    assert is_loopback_url("file:///etc/passwd") is False


@pytest.mark.asyncio
async def test_local_whisper_rejects_non_loopback_url() -> None:
    with pytest.raises(ValueError, match="non-loopback"):
        await transcribe_local_whisper(b"RIFF....", "https://remote.evil.example/v1/audio/transcriptions")


@pytest.mark.asyncio
async def test_local_whisper_transcribe_loopback_mock(monkeypatch: pytest.MonkeyPatch) -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        assert request.url.host == "127.0.0.1"
        return httpx.Response(200, json={"text": "打开备忘录"})

    transport = httpx.MockTransport(handler)
    real_client = httpx.AsyncClient

    def patched_client(*args: Any, **kwargs: Any) -> httpx.AsyncClient:
        kwargs["transport"] = transport
        return real_client(*args, **kwargs)

    monkeypatch.setattr("skywatch_brain.stt.httpx.AsyncClient", patched_client)

    settings = Settings(
        gemini_api_key="",
        openai_api_key="",
        skywatch_default_provider="ollama",
        skywatch_stt_mode="whisper_local",
        skywatch_whisper_local_url="http://127.0.0.1:8178/v1/audio/transcriptions",
    )
    text = await transcribe_ptt_wav(b"RIFF0000WAVEfmt ", settings, language="zh")
    assert text == "打开备忘录"


@pytest.mark.asyncio
async def test_ollama_vision_sse_streaming_without_cloud_keys(tmp_path: Path) -> None:
    sse_payload = (
        'data: {"choices":[{"delta":{"content":"box #1 \\"新建按钮\\"\\n"}}]}\n\n'
        'data: {"choices":[{"delta":{"content":"done \\"已在屏幕上标注新建按钮\\"\\n"}}]}\n\n'
        "data: [DONE]\n\n"
    )

    def handler(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == "http://127.0.0.1:11434/v1/chat/completions"
        body = json.loads(request.content.decode("utf-8"))
        assert body["model"] == "qwen2.5vl:7b"
        assert body["stream"] is True
        return httpx.Response(
            200,
            headers={"content-type": "text/event-stream"},
            content=sse_payload.encode("utf-8"),
        )

    settings = Settings(
        gemini_api_key="",
        openai_api_key="",
        skywatch_default_provider="ollama",
        skywatch_ollama_base_url="http://127.0.0.1:11434/v1",
        skywatch_ollama_model="qwen2.5vl:7b",
        skywatch_require_app_auth=False,
    )
    state = SessionState(provider="ollama", mode="guide", latest_ax=_sample_ax())
    sent: list[tuple[str, dict[str, Any]]] = []

    async def fake_send(msg_type: str, payload: dict[str, Any]) -> None:
        sent.append((msg_type, payload))

    async def noop_hd(_req_id: str, _roi: WireRect | None) -> None:
        return None

    engine = StreamingCUAEngine(
        settings=settings,
        state=state,
        grounder=PrecisionGrounder(state=state, request_hd_fn=noop_hd),
        send_control=fake_send,
        app_policy=AppPermissionStore(path=tmp_path / "perms.json"),
    )
    await engine._local_http.aclose()
    engine._local_http = httpx.AsyncClient(transport=httpx.MockTransport(handler))

    try:
        res = await engine.run_request("指出新建按钮在哪里", epoch_id=state.epoch_id)
        assert res["ok"] is True
        assert "新建按钮" in res["summary"]
        overlay_draws = [p for t, p in sent if t == "overlay.draw"]
        assert len(overlay_draws) == 1
        assert overlay_draws[0]["items"][0]["label"] == "新建按钮"
    finally:
        await engine.aclose()


# MARK: - 4. Local MCP Server End-to-End Against Live BrainSession


@pytest.mark.asyncio
async def test_mcp_server_end_to_end_control_bridge(tmp_path: Path) -> None:
    port = _free_port()
    token = "mcp_test_secret_token"
    runtime_path = tmp_path / "runtime.json"

    cfg = Settings(
        gemini_api_key="",
        openai_api_key="",
        skywatch_default_provider="ollama",
        skywatch_require_app_auth=False,
        skywatch_host="127.0.0.1",
        skywatch_port=port,
        skywatch_token=token,
    )
    server_task = asyncio.create_task(run_server(cfg, runtime_path=runtime_path))
    await asyncio.sleep(0.25)

    assert runtime_path.exists()
    rt = json.loads(runtime_path.read_text(encoding="utf-8"))
    assert rt["port"] == port
    assert rt["token"] == token

    received_actions: list[dict[str, Any]] = []
    received_overlays: list[dict[str, Any]] = []

    async def mock_macos_client() -> None:
        uri = f"ws://127.0.0.1:{port}/ws?token={token}"
        async with connect(uri) as ws:
            await ws.send(
                json.dumps(
                    {
                        "type": "session.hello",
                        "epoch_id": 1,
                        "ts_ms": 1,
                        "payload": {
                            "screen": {"width": 1920, "height": 1080, "scale": 2.0},
                            "provider": "ollama",
                            "mode": "act",
                            "pacing": "fast",
                        },
                    }
                )
            )
            await ws.send(
                json.dumps(
                    {
                        "type": "ax.snapshot",
                        "epoch_id": 1,
                        "ts_ms": 2,
                        "payload": _sample_ax(bundle_id="com.apple.Notes", pid=5566).model_dump(),
                    }
                )
            )
            async for raw in ws:
                if not isinstance(raw, str):
                    continue
                env = json.loads(raw)
                t = env.get("type")
                if t == "overlay.draw":
                    received_overlays.append(env["payload"])
                elif t == "action.execute":
                    cmd = env["payload"]
                    received_actions.append(cmd)
                    await ws.send(
                        json.dumps(
                            {
                                "type": "action.result",
                                "epoch_id": env["epoch_id"],
                                "ts_ms": 3,
                                "payload": {
                                    "action_id": cmd["action_id"],
                                    "ok": True,
                                    "ui_changed": True,
                                    "output": f"bg:{cmd['kind']}",
                                },
                            }
                        )
                    )

    mac_task = asyncio.create_task(mock_macos_client())
    await asyncio.sleep(0.25)

    try:
        mcp = SkywatchMCPServer(SkywatchControlClient(runtime_path=runtime_path))

        # 1. initialize & tools/list
        init_resp = await mcp.handle_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        assert init_resp is not None
        assert init_resp["result"]["serverInfo"]["name"] == "skywatch-mcp"

        list_resp = await mcp.handle_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        assert list_resp is not None
        tool_names = {t["name"] for t in list_resp["result"]["tools"]}
        assert {
            "skywatch_observe",
            "skywatch_run_task",
            "skywatch_act",
            "skywatch_overlay",
            "skywatch_set_mode",
            "skywatch_stop",
        }.issubset(tool_names)

        # 2. skywatch_observe
        obs_resp = await mcp.handle_message(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "skywatch_observe", "arguments": {}}}
        )
        assert obs_resp is not None
        assert obs_resp["result"]["isError"] is False
        obs_data = json.loads(obs_resp["result"]["content"][0]["text"])
        assert obs_data["active_app"] == "备忘录"
        assert obs_data["pid"] == 5566
        assert "#1 [button] 新建备忘录" in obs_data["ax_table"]

        # 3. skywatch_set_mode -> background
        mode_resp = await mcp.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "skywatch_set_mode", "arguments": {"mode": "background"}},
            }
        )
        assert mode_resp is not None
        assert mode_resp["result"]["isError"] is False

        # 4. skywatch_overlay
        ov_resp = await mcp.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {"name": "skywatch_overlay", "arguments": {"lines": 'box #1 "点这里"'}},
            }
        )
        assert ov_resp is not None
        assert ov_resp["result"]["isError"] is False
        await asyncio.sleep(0.05)
        assert len(received_overlays) == 1
        assert received_overlays[0]["items"][0]["label"] == "点这里"

        # 5. skywatch_act in background mode
        act_resp = await mcp.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {"name": "skywatch_act", "arguments": {"lines": "press #1"}},
            }
        )
        assert act_resp is not None
        assert act_resp["result"]["isError"] is False
        assert len(received_actions) == 1
        assert received_actions[0]["execution_mode"] == "background"
        assert received_actions[0]["target_pid"] == 5566

        # 6. skywatch_stop
        stop_resp = await mcp.handle_message(
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "skywatch_stop", "arguments": {}}}
        )
        assert stop_resp is not None
        assert stop_resp["result"]["isError"] is False
    finally:
        mac_task.cancel()
        server_task.cancel()
        for t in (mac_task, server_task):
            try:
                await t
            except asyncio.CancelledError:
                pass
