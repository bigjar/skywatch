"""Local MCP Server (`skywatch-mcp`) over JSON-RPC 2.0 stdio.

Connects to the live Skywatch Brain sidecar discovered via ~/.skywatch/runtime.json
(0600, loopback + auth token) so Claude Code, Codex CLI, and Cursor can observe the
screen, draw click-through overlays, and run Background/Act desktop tasks through
Skywatch's exact per-app authorization and safety gates.
"""

from __future__ import annotations

import asyncio
import json
import sys
from pathlib import Path
from typing import Any
from urllib.parse import urlencode

from websockets.asyncio.client import connect as ws_connect

from .main import RUNTIME_STATE_PATH

MCP_PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "skywatch-mcp", "version": "0.3.0"}

MCP_TOOLS: list[dict[str, Any]] = [
    {
        "name": "skywatch_observe",
        "description": (
            "Observe the active macOS window via Skywatch: returns active app, bundle ID, PID, "
            "window title, current mode (guide/background/act), numbered #1..#N Accessibility elements, "
            "and per-app authorization status."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
    {
        "name": "skywatch_run_task",
        "description": (
            "Execute a natural-language macOS desktop task using Skywatch's streaming vision/AX engine "
            "through its per-app authorization whitelist and high-risk confirmation gates."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {
                    "type": "string",
                    "description": "Natural-language task instruction (Chinese or English).",
                },
                "mode": {
                    "type": "string",
                    "enum": ["guide", "background", "act"],
                    "description": "Optional temporary mode override: 'background' (no cursor steal), 'act' (real mouse/keyboard), or 'guide' (overlay only).",
                },
            },
            "required": ["text"],
            "additionalProperties": False,
        },
    },
    {
        "name": "skywatch_act",
        "description": (
            "Execute one or more Skywatch DSL command lines directly (e.g. `open \"Notes\"`, "
            "`press #4`, `type #4 \"hello\"`, `click 500 500`, `press cmd+f`) through Skywatch's "
            "per-app whitelist and safety gates."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "lines": {
                    "type": "string",
                    "description": "Newline-separated Skywatch DSL commands.",
                },
                "mode": {
                    "type": "string",
                    "enum": ["guide", "background", "act"],
                    "description": "Optional mode override for these lines (default: current mode).",
                },
            },
            "required": ["lines"],
            "additionalProperties": False,
        },
    },
    {
        "name": "skywatch_overlay",
        "description": (
            "Draw click-through visual highlights on the user's macOS screen using Skywatch overlay DSL "
            "(`box #N \"label\"`, `spotlight #N \"label\"`, `circle X Y R \"label\"`, `arrow X1 Y1 X2 Y2 \"label\"`, `clear`)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "lines": {
                    "type": "string",
                    "description": "Newline-separated overlay DSL commands.",
                },
            },
            "required": ["lines"],
            "additionalProperties": False,
        },
    },
    {
        "name": "skywatch_set_mode",
        "description": "Switch Skywatch between 'guide' (overlay only), 'background' (CGEventPostToPid + AX without moving cursor), and 'act' (real mouse/keyboard).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {
                    "type": "string",
                    "enum": ["guide", "background", "act"],
                },
            },
            "required": ["mode"],
            "additionalProperties": False,
        },
    },
    {
        "name": "skywatch_stop",
        "description": "Immediately interrupt any running Skywatch task, flush audio, and clear overlays.",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
]

TOOL_TO_CONTROL_METHOD = {
    "skywatch_observe": "observe",
    "skywatch_run_task": "run_task",
    "skywatch_act": "act",
    "skywatch_overlay": "overlay",
    "skywatch_set_mode": "set_mode",
    "skywatch_stop": "stop",
}


class SkywatchControlClient:
    """Connects to the live Skywatch Brain `/control` endpoint from runtime.json."""

    def __init__(self, runtime_path: Path = RUNTIME_STATE_PATH) -> None:
        self.runtime_path = runtime_path

    def load_runtime(self) -> dict[str, Any]:
        if not self.runtime_path.exists():
            raise RuntimeError(
                "Skywatch Brain is not running (~/.skywatch/runtime.json not found). "
                "Please launch /Applications/Skywatch.app first."
            )
        try:
            data = json.loads(self.runtime_path.read_text(encoding="utf-8"))
        except Exception as exc:
            raise RuntimeError(f"Failed to read {self.runtime_path}: {exc}") from exc
        if not isinstance(data, dict) or not data.get("port"):
            raise RuntimeError("Invalid Skywatch runtime metadata.")
        return data

    async def call(self, method: str, params: dict[str, Any], timeout_s: float = 90.0) -> dict[str, Any]:
        info = self.load_runtime()
        host = str(info.get("host") or "127.0.0.1")
        port = int(info["port"])
        token = str(info.get("token") or "")
        qs = f"?{urlencode({'token': token})}" if token else ""
        uri = f"ws://{host}:{port}/control{qs}"

        try:
            async with ws_connect(uri, open_timeout=5.0, max_size=8 * 1024 * 1024) as ws:
                await ws.send(json.dumps({"id": 1, "method": method, "params": params}, ensure_ascii=False))
                raw = await asyncio.wait_for(ws.recv(), timeout=timeout_s)
                if isinstance(raw, bytes):
                    raw = raw.decode("utf-8", errors="ignore")
                return json.loads(raw)
        except OSError as exc:
            raise RuntimeError(
                f"Cannot reach Skywatch Brain at ws://{host}:{port}/control ({exc}). "
                "Make sure /Applications/Skywatch.app is open."
            ) from exc


class SkywatchMCPServer:
    def __init__(self, control_client: SkywatchControlClient | None = None) -> None:
        self.client = control_client or SkywatchControlClient()

    async def handle_message(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        method = str(msg.get("method", ""))
        req_id = msg.get("id")
        params = msg.get("params") or {}

        # Notifications (no id) require no response
        if method.startswith("notifications/"):
            return None

        if method == "initialize":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": MCP_PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                },
            }

        if method == "ping":
            return {"jsonrpc": "2.0", "id": req_id, "result": {}}

        if method == "tools/list":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"tools": MCP_TOOLS},
            }

        if method == "tools/call":
            tool_name = str(params.get("name", ""))
            arguments = params.get("arguments") or {}
            ctrl_method = TOOL_TO_CONTROL_METHOD.get(tool_name)
            if not ctrl_method:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32602, "message": f"Unknown tool: {tool_name}"},
                }
            try:
                res = await self.client.call(ctrl_method, arguments)
                is_err = not bool(res.get("ok", False))
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [
                            {
                                "type": "text",
                                "text": json.dumps(res, ensure_ascii=False, indent=2),
                            }
                        ],
                        "isError": is_err,
                    },
                }
            except Exception as exc:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": str(exc)}],
                        "isError": True,
                    },
                }

        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }


async def run_stdio_server(runtime_path: Path = RUNTIME_STATE_PATH) -> None:
    """Runs MCP JSON-RPC 2.0 loop over stdin/stdout (supports NDJSON and Content-Length framing)."""
    server = SkywatchMCPServer(SkywatchControlClient(runtime_path=runtime_path))
    loop = asyncio.get_running_loop()

    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)

    use_content_length = False

    def write_response(payload: dict[str, Any]) -> None:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        if use_content_length:
            header = f"Content-Length: {len(encoded)}\r\n\r\n".encode("ascii")
            sys.stdout.buffer.write(header + encoded)
        else:
            sys.stdout.buffer.write(encoded + b"\n")
        sys.stdout.buffer.flush()

    while True:
        line = await reader.readline()
        if not line:
            break
        stripped = line.strip()
        if not stripped:
            continue

        raw_json: bytes
        if stripped.lower().startswith(b"content-length:"):
            use_content_length = True
            length = int(stripped.split(b":", 1)[1].strip())
            # Consume remaining headers until blank line
            while True:
                hdr = await reader.readline()
                if not hdr or hdr in {b"\r\n", b"\n"}:
                    break
            raw_json = await reader.readexactly(length)
        else:
            raw_json = stripped

        try:
            msg = json.loads(raw_json.decode("utf-8"))
        except json.JSONDecodeError:
            write_response(
                {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}
            )
            continue

        resp = await server.handle_message(msg)
        if resp is not None:
            write_response(resp)


def cli() -> None:
    try:
        asyncio.run(run_stdio_server())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    cli()
