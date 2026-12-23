from __future__ import annotations

import asyncio
import time
import uuid
from collections.abc import Awaitable, Callable
from typing import Any

from .grounding import PrecisionGrounder, summarize_ax_tree
from .protocol import ActionCommand, ConfirmRequest, OverlayItem, WireRect
from .safety import evaluate_action_safety
from .state import SessionState

SendControlFn = Callable[[str, dict[str, Any]], Awaitable[None]]


SYSTEM_PROMPT = """You are Skywatch, a real-time macOS computer-use and visual-guidance assistant.
You receive live screen updates and voice/text instructions from the user.

Capabilities & Rules:
1. You have BOTH visual Overlay tools (`overlay_highlight`, `overlay_circle`, `overlay_arrow`, `overlay_clear`) and macOS desktop control tools (`click_target`, `type_text`, `press_hotkey`, `scroll`, `open_app`, `wait_ms`, `inspect_ui_tree`).
2. Respect the current mode:
   - In GUIDE mode: NEVER call desktop control tools (`click_target`, `type_text`, etc.). Instead, use `overlay_highlight`, `overlay_circle`, and `overlay_arrow` to visually point out buttons/areas while explaining clearly.
   - In ACT mode: Execute desktop tasks directly, using concise visual overlays when helpful so the user can follow your steps.
3. Prefer semantic `target` names (exact button/field labels visible on screen) so Skywatch's L1 Accessibility grounder hits pixel-perfect coordinates in <50ms. You may also pass `approx_x` and `approx_y` (in logical screen coordinates) to speed up L2 1:1 HD ROI grounding when clicking custom UI or icons.
4. Set `requires_confirm=true` before irreversible, external-impact, or sensitive actions (sending emails/messages, deleting files, payments, terminal commands with side effects).
5. Keep spoken responses brief, natural, and interruptible. If the user interrupts or steers mid-task, immediately adapt.
"""


TOOL_SPECS: list[dict[str, Any]] = [
    {
        "name": "overlay_highlight",
        "description": "Draw a glowing highlight box and optional label over a UI element on the user's screen.",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Visible label or description of the UI element to highlight."},
                "label": {"type": "string", "description": "Short caption pill to display above the box."},
                "color": {"type": "string", "enum": ["sky", "amber", "emerald", "rose"]},
                "approx_x": {"type": "number", "description": "Optional approximate X in logical screen points."},
                "approx_y": {"type": "number", "description": "Optional approximate Y in logical screen points."},
                "ttl_ms": {"type": "integer", "description": "Duration in ms before fading out (default 4000)."},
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
                "target": {"type": "string", "description": "UI element label or description."},
                "label": {"type": "string", "description": "Optional short caption."},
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
        "description": "Draw a directional arrow from one UI region/point to another to guide the user.",
        "parameters": {
            "type": "object",
            "properties": {
                "from_target": {"type": "string", "description": "Starting UI element description."},
                "to_target": {"type": "string", "description": "Destination UI element description."},
                "label": {"type": "string"},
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
                "filter_text": {"type": "string", "description": "Optional substring to filter elements by label or role."},
            },
        },
    },
    {
        "name": "click_target",
        "description": "Click a UI element on screen (Act mode only). Uses AX tree first and 1:1 HD vision fallback.",
        "parameters": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Exact or descriptive label of the button/link/field to click."},
                "button": {"type": "string", "enum": ["left", "right"], "description": "Mouse button (default left)."},
                "clicks": {"type": "integer", "description": "1 for single click, 2 for double click."},
                "approx_x": {"type": "number"},
                "approx_y": {"type": "number"},
                "requires_confirm": {"type": "boolean", "description": "Set true for sensitive or irreversible clicks."},
            },
            "required": ["target"],
        },
    },
    {
        "name": "type_text",
        "description": "Type text into the currently focused field, or optionally click a target field first (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Text to type."},
                "target": {"type": "string", "description": "Optional text field label to focus before typing."},
                "press_enter": {"type": "boolean", "description": "Whether to press Return after typing."},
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
                "keys": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Key sequence including modifiers like cmd, shift, option, ctrl.",
                },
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
                "amount": {"type": "integer", "description": "Scroll pixel delta magnitude (default 360)."},
                "target": {"type": "string", "description": "Optional element to hover before scrolling."},
            },
            "required": ["direction"],
        },
    },
    {
        "name": "open_app",
        "description": "Launch or focus a macOS application by name, e.g. 'Safari', 'Notes', 'Terminal' (Act mode only).",
        "parameters": {
            "type": "object",
            "properties": {
                "app_name": {"type": "string"},
            },
            "required": ["app_name"],
        },
    },
    {
        "name": "wait_ms",
        "description": "Wait briefly for a UI transition or animation to finish.",
        "parameters": {
            "type": "object",
            "properties": {
                "ms": {"type": "integer", "description": "Milliseconds to wait (max 5000)."},
            },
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
    ) -> None:
        self.state = state
        self.grounder = grounder
        self.send_control = send_control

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
        return result

    async def _dispatch(self, name: str, args: dict[str, Any], epoch_id: int) -> dict[str, Any]:
        if name == "inspect_ui_tree":
            summary = summarize_ax_tree(self.state.latest_ax, filter_text=args.get("filter_text"))
            return {"ok": True, "ui_tree": summary}

        if name == "overlay_clear":
            await self.send_control("overlay.clear", {"ids": None})
            return {"ok": True}

        if name == "overlay_highlight":
            target = str(args.get("target", ""))
            grounded = await self.grounder.ground(
                target=target,
                approx_x=args.get("approx_x"),
                approx_y=args.get("approx_y"),
            )
            if not grounded:
                return {"ok": False, "error": f"could_not_locate:{target}"}
            item = OverlayItem(
                id=f"box_{uuid.uuid4().hex[:6]}",
                kind="box",
                x=grounded.rect.x,
                y=grounded.rect.y,
                w=grounded.rect.w,
                h=grounded.rect.h,
                label=args.get("label") or grounded.matched_label,
                color=args.get("color", "sky"),
                ttl_ms=int(args.get("ttl_ms", 4500)),
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False})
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
                color=args.get("color", "emerald"),
                ttl_ms=int(args.get("ttl_ms", 4500)),
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False})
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
                from_x = max(40.0, to_g.x - 120.0)
                from_y = max(40.0, to_g.y - 70.0)

            item = OverlayItem(
                id=f"arrow_{uuid.uuid4().hex[:6]}",
                kind="arrow",
                x=float(from_x),
                y=float(from_y),
                to_x=to_g.x,
                to_y=to_g.y,
                label=args.get("label"),
                color=args.get("color", "amber"),
                ttl_ms=int(args.get("ttl_ms", 4500)),
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False})
            return {"ok": True}

        # Desktop control tools require ACT mode
        if self.state.mode != "act":
            return {
                "ok": False,
                "error": "blocked_in_guide_mode",
                "hint": "Skywatch is in Guide mode. Use overlay_highlight / overlay_circle / overlay_arrow instead.",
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

            # Show brief target highlight before clicking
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
                            ttl_ms=1200,
                        ).model_dump()
                    ],
                    "replace": False,
                },
            )
            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind=kind,
                    x=grounded.x,
                    y=grounded.y,
                    preview_ms=self.state.pacing_preview_ms(),
                ),
                epoch_id=epoch_id,
            )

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
                ),
                epoch_id=epoch_id,
            )
            if res.get("ok") and args.get("press_enter"):
                return await self._dispatch_action(
                    ActionCommand(
                        action_id=f"act_{uuid.uuid4().hex[:8]}",
                        kind="hotkey",
                        keys=["return"],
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
                ),
                epoch_id=epoch_id,
            )

        if name == "open_app":
            app_name = str(args.get("app_name", ""))
            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="open_app",
                    app_name=app_name,
                ),
                epoch_id=epoch_id,
            )

        if name == "wait_ms":
            ms = max(50, min(int(args.get("ms", 400)), 5000))
            return await self._dispatch_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="wait",
                    ms=ms,
                ),
                epoch_id=epoch_id,
            )

        return {"ok": False, "error": f"unknown_tool:{name}"}

    async def _enforce_safety(
        self,
        kind: str,
        target_label: str | None = None,
        target_rect: WireRect | None = None,
        text: str | None = None,
        keys: list[str] | None = None,
        model_flagged: bool = False,
        epoch_id: int = 0,
    ) -> bool:
        decision = evaluate_action_safety(
            kind=kind,
            target_label=target_label,
            text=text,
            keys=keys,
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

        try:
            approved = await asyncio.wait_for(fut, timeout=120.0)
            return approved and self.state.is_epoch_current(epoch_id)
        except (TimeoutError, asyncio.CancelledError):
            self.state.pending_confirms.pop(confirm_id, None)
            return False

    async def _dispatch_action(self, cmd: ActionCommand, epoch_id: int) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        await self.send_control("hud.status", {"state": "acting", "message": f"Executing {cmd.kind}..."})
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self.state.pending_actions[cmd.action_id] = fut
        await self.send_control("action.execute", cmd.model_dump())

        try:
            res = await asyncio.wait_for(fut, timeout=15.0)
            return res
        except TimeoutError:
            self.state.pending_actions.pop(cmd.action_id, None)
            return {"ok": False, "error": "action_timeout"}
