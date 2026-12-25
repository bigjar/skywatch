from __future__ import annotations

import asyncio
import logging
import time
import uuid
from collections.abc import Awaitable, Callable
from typing import Any

from .audit import AuditLogger
from .grounding import PrecisionGrounder, summarize_ax_tree
from .protocol import (
    ActionCommand,
    ActivityEvent,
    AXWindowSnapshot,
    ConfirmRequest,
    OverlayItem,
    WireRect,
)
from .safety import evaluate_action_safety
from .state import SessionState

logger = logging.getLogger("skywatch.tools")

SendControlFn = Callable[[str, dict[str, Any]], Awaitable[None]]
PlanExecuteFn = Callable[[str, int], Awaitable[dict[str, Any]]]


SYSTEM_PROMPT = """You are Skywatch, a commercial-grade real-time macOS computer-use and visual-guidance assistant.
You receive live screen updates, active Accessibility trees, and voice/text instructions from the user.

Capabilities & Rules:
1. You have visual Overlay tools (`overlay_highlight`, `overlay_circle`, `overlay_arrow`, `overlay_spotlight`, `overlay_clear`), desktop control tools (`click_target`, `type_text`, `press_hotkey`, `scroll`, `open_app`, `wait_ms`, `inspect_ui_tree`), fast hybrid macOS shortcuts (`open_url`, `clipboard_read`, `clipboard_write`, `run_applescript`), and the Slow-Brain multi-step orchestrator (`plan_and_execute`).
2. Respect the current mode:
   - In GUIDE mode: NEVER call desktop control tools (`click_target`, `type_text`, `run_applescript`, etc.). Instead, use `overlay_spotlight`, `overlay_highlight`, `overlay_circle`, and `overlay_arrow` with `step_number` to walk the user visually through the UI.
   - In ACT mode: For simple 1-step actions (like opening an app or pressing a hotkey), execute directly. For ANY multi-step workflow (2+ steps across apps, messaging a contact, searching & clicking inside an app), ALWAYS call `plan_and_execute(goal)` with the COMPLETE user goal including all specific names, message content, and details so Skywatch's GPT-6.1 Terra visual Computer-Use loop executes it step by step while seeing live HD screens.
3. Prefer fast hybrid macOS tools (`open_url`, `open_app`, `clipboard_read`, `run_applescript`) when faster and more reliable than blind clicking.
4. Prefer exact visible labels in `target` so L1 AX grounder hits in <50ms; optionally include `approx_x`/`approx_y` to accelerate L2 Set-of-Mark + 1:1 HD ROI grounding.
5. Every desktop action returns closed-loop post-action verification (`ui_changed`, `active_app`, `window_title`) — verify before proceeding.
6. Set `requires_confirm=true` before sensitive or irreversible operations. Keep spoken feedback crisp, natural, and immediately interruptible.
"""


TOOL_SPECS: list[dict[str, Any]] = [
    {
        "name": "overlay_highlight",
        "description": "Draw a glowing highlight box and optional numbered step label over a UI element.",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Visible label or description of the UI element."},
                "label": {"type": "string", "description": "Short caption pill displayed above the box."},
                "step_number": {"type": "integer", "description": "Optional step badge number (1, 2, 3...)."},
                "color": {"type": "string", "enum": ["sky", "amber", "emerald", "rose"]},
                "approx_x": {"type": "number"},
                "approx_y": {"type": "number"},
                "ttl_ms": {"type": "integer"},
            },
            "required": ["target"],
        },
    },
    {
        "name": "overlay_spotlight",
        "description": "Dim the surrounding screen gently with a luminous cutout spotlighting a single UI control (ideal for Guide mode).",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string"},
                "label": {"type": "string"},
                "step_number": {"type": "integer"},
                "color": {"type": "string", "enum": ["sky", "amber", "emerald", "rose"]},
                "approx_x": {"type": "number"},
                "approx_y": {"type": "number"},
                "ttl_ms": {"type": "integer"},
            },
            "required": ["target"],
        },
    },
    {
        "name": "overlay_circle",
        "description": "Draw a pulsing callout circle around a target UI element or screen point.",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string"},
                "label": {"type": "string"},
                "step_number": {"type": "integer"},
                "color": {"type": "string", "enum": ["sky", "amber", "emerald", "rose"]},
                "approx_x": {"type": "number"},
                "approx_y": {"type": "number"},
                "ttl_ms": {"type": "integer"},
            },
            "required": ["target"],
        },
    },
    {
        "name": "overlay_arrow",
        "description": "Draw a smooth curved directional arrow from one UI region/point to another.",
        "parameters": {
            "type": "object",
            "properties": {
                "from_target": {"type": "string"},
                "to_target": {"type": "string"},
                "label": {"type": "string"},
                "step_number": {"type": "integer"},
                "color": {"type": "string", "enum": ["sky", "amber", "emerald", "rose"]},
                "from_x": {"type": "number"},
                "from_y": {"type": "number"},
                "to_x": {"type": "number"},
                "to_y": {"type": "number"},
                "ttl_ms": {"type": "integer"},
            },
            "required": ["to_target"],
        },
    },
    {
        "name": "overlay_clear",
        "description": "Clear all active visual overlay annotations from the screen.",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "inspect_ui_tree",
        "description": "Inspect the active macOS window's Accessibility UI elements with exact labels and coordinates.",
        "parameters": {
            "type": "object",
            "properties": {
                "filter_text": {"type": "string"},
            },
        },
    },
    {
        "name": "plan_and_execute",
        "description": "Delegate a complex multi-step workflow to Skywatch's Slow-Brain Planner, displaying a live step timeline in the HUD.",
        "parameters": {
            "type": "object",
            "properties": {
                "goal": {"type": "string", "description": "Clear description of the multi-step goal to accomplish."},
            },
            "required": ["goal"],
        },
    },
    {
        "name": "click_target",
        "description": "Click a UI element on screen (Act mode only). Uses L1 AX tree first and L2 Set-of-Mark + 1:1 HD vision fallback, returning closed-loop verification.",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string"},
                "button": {"type": "string", "enum": ["left", "right"]},
                "clicks": {"type": "integer"},
                "approx_x": {"type": "number"},
                "approx_y": {"type": "number"},
                "requires_confirm": {"type": "boolean"},
            },
            "required": ["target"],
        },
    },
    {
        "name": "type_text",
        "description": "Type text (IME-safe for Chinese/CJK/emoji via clipboard preservation) into the focused field or an optional target field (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "target": {"type": "string"},
                "press_enter": {"type": "boolean"},
                "requires_confirm": {"type": "boolean"},
            },
            "required": ["text"],
        },
    },
    {
        "name": "press_hotkey",
        "description": "Press a macOS keyboard shortcut such as ['cmd', 'c'], ['cmd', 'space'], ['return'] (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "keys": {"type": "array", "items": {"type": "string"}},
                "requires_confirm": {"type": "boolean"},
            },
            "required": ["keys"],
        },
    },
    {
        "name": "scroll",
        "description": "Scroll vertically or horizontally at the current or target position (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
                "amount": {"type": "integer"},
                "target": {"type": "string"},
            },
            "required": ["direction"],
        },
    },
    {
        "name": "open_app",
        "description": "Launch or focus a macOS application by name, e.g. 'Safari', 'Notes', 'Terminal' (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {"app_name": {"type": "string"}},
            "required": ["app_name"],
        },
    },
    {
        "name": "open_url",
        "description": "Open an HTTP/HTTPS URL directly in the user's default macOS browser (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "requires_confirm": {"type": "boolean"},
            },
            "required": ["url"],
        },
    },
    {
        "name": "clipboard_read",
        "description": "Read the current plain-text content of the macOS system clipboard.",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "clipboard_write",
        "description": "Copy plain text to the macOS system clipboard (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "run_applescript",
        "description": "Execute a concise macOS AppleScript snippet for fast native app automation (Act mode only, safety-checked).",
        "parameters": {
            "type": "object",
            "properties": {
                "script": {"type": "string"},
                "requires_confirm": {"type": "boolean"},
            },
            "required": ["script"],
        },
    },
    {
        "name": "wait_ms",
        "description": "Wait briefly for a UI transition or animation to finish.",
        "parameters": {
            "type": "object",
            "properties": {"ms": {"type": "integer"}},
            "required": ["ms"],
        },
    },
]


class ToolExecutor:
    def __init__(
        self,
        state: SessionState,
        grounder: PrecisionGrounder,
        send_control: SendControlFn,
        audit: AuditLogger | None = None,
        plan_execute_fn: PlanExecuteFn | None = None,
    ) -> None:
        self.state = state
        self.grounder = grounder
        self.send_control = send_control
        self.audit = audit
        self.plan_execute_fn = plan_execute_fn

    async def execute(self, name: str, args: dict[str, Any], epoch_id: int) -> dict[str, Any]:
        started = time.perf_counter()
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        try:
            result = await self._dispatch(name, args, epoch_id)
        except Exception as exc:
            result = {"ok": False, "error": str(exc)}

        elapsed_ms = int((time.perf_counter() - started) * 1000)
        result.setdefault("latency_ms", elapsed_ms)

        if result.get("ok"):
            self.state.metrics.actions_ok += 1

        if self.audit:
            self.audit.record(
                "tool_call",
                {
                    "tool": name,
                    "epoch_id": epoch_id,
                    "ok": result.get("ok", False),
                    "source": result.get("source"),
                    "latency_ms": elapsed_ms,
                    "error": result.get("error"),
                },
            )

        badge = str(result.get("source") or ("OK" if result.get("ok") else "ERR")).upper()
        await self.send_control(
            "activity.event",
            ActivityEvent(
                id=f"ev_{uuid.uuid4().hex[:6]}",
                role="tool",
                title=name,
                detail=str(args.get("target") or args.get("app_name") or args.get("url") or args.get("goal") or "")[:64]
                or (None if result.get("ok") else str(result.get("error"))),
                badge=badge,
            ).model_dump(),
        )
        return result

    async def _dispatch(self, name: str, args: dict[str, Any], epoch_id: int) -> dict[str, Any]:
        if name == "inspect_ui_tree":
            summary = summarize_ax_tree(self.state.latest_ax, filter_text=args.get("filter_text"))
            return {"ok": True, "ui_tree": summary}

        if name == "clipboard_read":
            return await self._dispatch_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="clipboard_read", verify_after=False),
                epoch_id=epoch_id,
            )

        if name == "plan_and_execute":
            if not self.plan_execute_fn:
                return {"ok": False, "error": "planner_unavailable"}
            goal = str(args.get("goal", "")).strip()
            if not goal:
                return {"ok": False, "error": "missing_goal"}
            return await self.plan_execute_fn(goal, epoch_id)

        if name == "overlay_clear":
            await self.send_control("overlay.clear", {"ids": None})
            return {"ok": True}

        if name in {"overlay_highlight", "overlay_spotlight"}:
            target = str(args.get("target", ""))
            grounded = await self.grounder.ground(
                target=target,
                approx_x=args.get("approx_x"),
                approx_y=args.get("approx_y"),
            )
            if not grounded:
                return {"ok": False, "error": f"could_not_locate:{target}"}

            items = []
            if name == "overlay_spotlight":
                items.append(
                    OverlayItem(
                        id=f"spot_{uuid.uuid4().hex[:6]}",
                        kind="spotlight",
                        x=grounded.rect.x,
                        y=grounded.rect.y,
                        w=grounded.rect.w,
                        h=grounded.rect.h,
                        color=args.get("color", "emerald"),
                        ttl_ms=int(args.get("ttl_ms", 5000)),
                    ).model_dump()
                )
            items.append(
                OverlayItem(
                    id=f"box_{uuid.uuid4().hex[:6]}",
                    kind="box",
                    x=grounded.rect.x,
                    y=grounded.rect.y,
                    w=grounded.rect.w,
                    h=grounded.rect.h,
                    label=args.get("label") or grounded.matched_label,
                    step_number=args.get("step_number"),
                    color=args.get("color", "emerald" if name == "overlay_spotlight" else "sky"),
                    ttl_ms=int(args.get("ttl_ms", 5000)),
                ).model_dump()
            )
            await self.send_control("overlay.draw", {"items": items, "replace": False, "edge_state": "guiding"})
            return {"ok": True, "source": grounded.source, "rect": grounded.rect.model_dump()}

        if name == "overlay_circle":
            target = str(args.get("target", ""))
            grounded = await self.grounder.ground(
                target=target,
                approx_x=args.get("approx_x"),
                approx_y=args.get("approx_y"),
            )
            if not grounded:
                return {"ok": False, "error": f"could_not_locate:{target}"}
            diameter = max(48.0, min(140.0, max(grounded.rect.w, grounded.rect.h) + 18.0))
            item = OverlayItem(
                id=f"circle_{uuid.uuid4().hex[:6]}",
                kind="circle",
                x=grounded.x,
                y=grounded.y,
                w=diameter,
                h=diameter,
                label=args.get("label") or grounded.matched_label,
                step_number=args.get("step_number"),
                color=args.get("color", "emerald"),
                ttl_ms=int(args.get("ttl_ms", 5000)),
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False, "edge_state": "guiding"})
            return {"ok": True, "source": grounded.source, "x": grounded.x, "y": grounded.y}

        if name == "overlay_arrow":
            to_g = await self.grounder.ground(
                target=str(args.get("to_target", "")),
                approx_x=args.get("to_x"),
                approx_y=args.get("to_y"),
            )
            if not to_g:
                return {"ok": False, "error": "could_not_locate_to_target"}

            from_x = args.get("from_x")
            from_y = args.get("from_y")
            if args.get("from_target"):
                from_g = await self.grounder.ground(
                    target=str(args["from_target"]),
                    approx_x=from_x,
                    approx_y=from_y,
                )
                if from_g:
                    from_x, from_y = from_g.x, from_g.y

            if from_x is None or from_y is None:
                from_x = max(40.0, to_g.x - 130.0)
                from_y = max(40.0, to_g.y - 75.0)

            item = OverlayItem(
                id=f"arrow_{uuid.uuid4().hex[:6]}",
                kind="arrow",
                x=float(from_x),
                y=float(from_y),
                to_x=to_g.x,
                to_y=to_g.y,
                label=args.get("label"),
                step_number=args.get("step_number"),
                color=args.get("color", "amber"),
                ttl_ms=int(args.get("ttl_ms", 5000)),
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False, "edge_state": "guiding"})
            return {"ok": True, "source": to_g.source}

        if name == "wait_ms":
            ms = max(50, min(int(args.get("ms", 400)), 5000))
            return await self._dispatch_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="wait", ms=ms, verify_after=False),
                epoch_id=epoch_id,
            )

        # Desktop mutation tools require ACT or BACKGROUND mode
        if self.state.mode not in {"act", "background"}:
            return {
                "ok": False,
                "error": "blocked_in_guide_mode",
                "hint": "Skywatch is in Guide mode. Use overlay_spotlight / overlay_highlight / overlay_circle / overlay_arrow instead.",
            }

        if name == "click_target":
            target = str(args.get("target", ""))
            grounded = await self.grounder.ground(
                target=target,
                approx_x=args.get("approx_x"),
                approx_y=args.get("approx_y"),
            )
            if not grounded:
                return {"ok": False, "error": f"could_not_locate:{target}"}

            button = str(args.get("button", "left"))
            clicks = int(args.get("clicks", 1))
            kind = "right_click" if button == "right" else ("double_click" if clicks >= 2 else "click")

            approved = await self._enforce_safety(
                kind=kind,
                target_label=grounded.matched_label,
                target_rect=grounded.rect,
                model_flagged=bool(args.get("requires_confirm", False)),
                epoch_id=epoch_id,
            )
            if not approved:
                return {"ok": False, "error": "user_declined_confirmation"}

            await self.send_control(
                "overlay.draw",
                {
                    "items": [
                        OverlayItem(
                            id="active_target",
                            kind="box",
                            x=grounded.rect.x,
                            y=grounded.rect.y,
                            w=grounded.rect.w,
                            h=grounded.rect.h,
                            label=grounded.matched_label,
                            color="sky",
                            ttl_ms=1100,
                        ).model_dump()
                    ],
                    "replace": False,
                    "edge_state": "acting",
                },
            )
            res = await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind=kind,
                    x=grounded.x,
                    y=grounded.y,
                    preview_ms=self.state.pacing_preview_ms(),
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )
            res["source"] = grounded.source
            return res

        if name == "type_text":
            text = str(args.get("text", ""))
            target = args.get("target")
            if target:
                click_res = await self._dispatch("click_target", {"target": target}, epoch_id)
                if not click_res.get("ok"):
                    return click_res

            approved = await self._enforce_safety(
                kind="type_text",
                target_label=target,
                text=text,
                model_flagged=bool(args.get("requires_confirm", False)),
                epoch_id=epoch_id,
            )
            if not approved:
                return {"ok": False, "error": "user_declined_confirmation"}

            res = await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="type_text",
                    text=text,
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )
            if res.get("ok") and args.get("press_enter"):
                return await self._dispatch_action(
                    ActionCommand(
                        action_id=f"act_{uuid.uuid4().hex[:8]}",
                        kind="hotkey",
                        keys=["return"],
                        verify_after=True,
                    ),
                    epoch_id=epoch_id,
                )
            return res

        if name == "press_hotkey":
            keys = [str(k) for k in args.get("keys", [])]
            approved = await self._enforce_safety(
                kind="hotkey",
                keys=keys,
                model_flagged=bool(args.get("requires_confirm", False)),
                epoch_id=epoch_id,
            )
            if not approved:
                return {"ok": False, "error": "user_declined_confirmation"}

            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="hotkey",
                    keys=keys,
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )

        if name == "scroll":
            direction = str(args.get("direction", "down")).lower()
            amount = abs(int(args.get("amount", 360)))
            dx, dy = 0.0, 0.0
            if direction == "down":
                dy = -float(amount)
            elif direction == "up":
                dy = float(amount)
            elif direction == "left":
                dx = float(amount)
            elif direction == "right":
                dx = -float(amount)

            x, y = None, None
            if args.get("target"):
                g = await self.grounder.ground(target=str(args["target"]))
                if g:
                    x, y = g.x, g.y

            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="scroll",
                    x=x,
                    y=y,
                    dx=dx,
                    dy=dy,
                    verify_after=False,
                ),
                epoch_id=epoch_id,
            )

        if name == "open_app":
            app_name = str(args.get("app_name", ""))
            res = await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="open_app",
                    app_name=app_name,
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )
            res["source"] = "app"
            return res

        if name == "open_url":
            url = str(args.get("url", ""))
            approved = await self._enforce_safety(
                kind="open_url",
                url=url,
                model_flagged=bool(args.get("requires_confirm", False)),
                epoch_id=epoch_id,
            )
            if not approved:
                return {"ok": False, "error": "user_declined_confirmation"}
            res = await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="open_url",
                    url=url,
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )
            res["source"] = "url"
            return res

        if name == "clipboard_write":
            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="clipboard_write",
                    text=str(args.get("text", "")),
                    verify_after=False,
                ),
                epoch_id=epoch_id,
            )

        if name == "run_applescript":
            script = str(args.get("script", ""))
            approved = await self._enforce_safety(
                kind="applescript",
                script=script,
                model_flagged=bool(args.get("requires_confirm", False)),
                epoch_id=epoch_id,
            )
            if not approved:
                return {"ok": False, "error": "user_declined_confirmation"}
            res = await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="applescript",
                    script=script,
                    verify_after=True,
                ),
                epoch_id=epoch_id,
            )
            res["source"] = "applescript"
            return res

        return {"ok": False, "error": f"unknown_tool:{name}"}

    async def _enforce_safety(
        self,
        kind: str,
        target_label: str | None = None,
        target_rect: WireRect | None = None,
        text: str | None = None,
        keys: list[str] | None = None,
        url: str | None = None,
        script: str | None = None,
        model_flagged: bool = False,
        epoch_id: int = 0,
    ) -> bool:
        decision = evaluate_action_safety(
            kind=kind,
            target_label=target_label,
            text=text,
            keys=keys,
            url=url,
            script=script,
            ax_snapshot=self.state.latest_ax,
            model_flagged=model_flagged,
            pacing=self.state.pacing,
        )
        if not decision.requires_confirm:
            return True

        if not self.state.is_epoch_current(epoch_id):
            return False

        confirm_id = f"cfm_{uuid.uuid4().hex[:8]}"
        req = ConfirmRequest(
            confirm_id=confirm_id,
            title=decision.title,
            reason=decision.reason,
            risk="high" if decision.risk == "high" else "medium",
            target_rect=target_rect,
            action_summary=decision.action_summary,
        )

        loop = asyncio.get_running_loop()
        fut: asyncio.Future[bool] = loop.create_future()
        self.state.pending_confirms[confirm_id] = fut
        await self.send_control("confirm.request", req.model_dump())
        await self.send_control(
            "activity.event",
            ActivityEvent(
                id=f"ev_{uuid.uuid4().hex[:6]}",
                role="safety",
                title=decision.title,
                detail=decision.action_summary,
                badge="CONFIRM",
            ).model_dump(),
        )

        try:
            approved = await asyncio.wait_for(fut, timeout=120.0)
            if self.audit:
                self.audit.record(
                    "safety_confirm",
                    {"confirm_id": confirm_id, "summary": decision.action_summary, "approved": approved},
                )
            return approved and self.state.is_epoch_current(epoch_id)
        except (TimeoutError, asyncio.CancelledError):
            self.state.pending_confirms.pop(confirm_id, None)
            return False

    async def _dispatch_action(self, cmd: ActionCommand, epoch_id: int) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        await self.send_control(
            "hud.status",
            {
                "state": "acting",
                "message": f"Executing {cmd.kind}...",
                "metrics": self.state.metrics.to_dict(),
            },
        )
        cmd.execution_mode = "background" if self.state.mode == "background" else "act"
        if cmd.target_pid is None:
            cmd.target_pid = self.state.target_pid or (self.state.latest_ax.pid if self.state.latest_ax else None)
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self.state.pending_actions[cmd.action_id] = fut
        await self.send_control("action.execute", cmd.model_dump())

        try:
            raw_res = await asyncio.wait_for(fut, timeout=15.0)
        except TimeoutError:
            self.state.pending_actions.pop(cmd.action_id, None)
            return {"ok": False, "error": "action_timeout"}

        # Closed-loop post-action observation update
        out: dict[str, Any] = {
            "ok": bool(raw_res.get("ok", False)),
            "error": raw_res.get("error"),
            "ui_changed": bool(raw_res.get("ui_changed", False)),
        }
        if raw_res.get("output") is not None:
            out["output"] = raw_res["output"]

        post_ax_raw = raw_res.get("post_ax")
        if isinstance(post_ax_raw, dict):
            try:
                post_ax = AXWindowSnapshot.model_validate(post_ax_raw)
                self.state.latest_ax = post_ax
                out["active_app"] = post_ax.app_name
                out["window_title"] = post_ax.window_title
                out["element_count"] = len(post_ax.elements)
            except Exception as exc:
                logger.debug("Failed to parse post_ax snapshot: %s", exc)

        return out
