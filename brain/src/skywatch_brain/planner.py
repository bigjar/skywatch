from __future__ import annotations

import asyncio
import json
import logging
import re
import uuid
from collections.abc import Awaitable, Callable
from typing import Any

from .grounding import PrecisionGrounder, render_som_image, summarize_ax_tree
from .protocol import ActivityEvent, PlanStep, PlanUpdate
from .state import SessionState

logger = logging.getLogger("skywatch.planner")

PlannerGenerateFn = Callable[[str, bytes | None], Awaitable[str]]
SendControlFn = Callable[[str, dict[str, Any]], Awaitable[None]]
RunToolFn = Callable[[str, dict[str, Any], int], Awaitable[dict[str, Any]]]


ITERATIVE_CUA_PROMPT = """You are Skywatch's high-precision macOS Computer-Use Brain (powered by GPT-6.1 Terra / Gemini Vision).
You are executing a multi-step desktop goal in an iterative Observe -> Act -> Observe loop.

User Goal:
{goal}

Current Mode: {mode}
- If mode == "guide": ONLY use overlay tools (`overlay_highlight`, `overlay_circle`, `overlay_arrow`, `overlay_spotlight`, `wait_ms`).
- If mode == "act": You can use `open_app`, `open_url`, `click_target`, `type_text`, `press_hotkey`, `scroll`, `clipboard_read`, `clipboard_write`, `run_applescript`, `overlay_highlight`, `wait_ms`.

Screen Logical Size: {screen_w} x {screen_h}
Numbered Set-of-Mark boxes visible in the screenshot:
{som_legend}

Active macOS Window Accessibility Tree:
{ax_summary}

Steps Already Executed:
{history}

Instructions:
1. Carefully inspect the live screenshot and UI tree to see the ACTUAL current state of the desktop.
2. Decide the SINGLE BEST next action to move directly toward completing the goal.
3. If the target is clearly visible in the screenshot, provide BOTH `target` (visible text/label) AND `approx_x`/`approx_y` (in logical screen coordinates 0..{screen_w} x 0..{screen_h}) or pick the exact visible label from the Set-of-Mark legend so clicking hits with 100% precision.
4. For sensitive actions (e.g., clicking "发送" / "Send" / "删除" / "Pay"), set `"requires_confirm": true` in `args`.
5. If the goal is ALREADY complete (or you need clarification from the user, e.g. what message text to send), set `"done": true` and explain concisely in `"summary"`.

Return ONLY valid JSON:
- To take the next step:
  {{
    "done": false,
    "step_title": "简短中文步骤名 (2-8字)",
    "tool": "tool_name",
    "args": {{}}
  }}
- When finished or awaiting user input:
  {{
    "done": true,
    "summary": "简短中文结果说明"
  }}
"""


class TaskPlanner:
    """Iterative visual Computer-Use loop (Observe HD+SoM -> Decide next action -> Execute -> Repeat).
    Also supports legacy batch `steps` responses for backward compatibility.
    """

    MAX_ITERATIONS = 10

    def __init__(
        self,
        state: SessionState,
        generate_plan_fn: PlannerGenerateFn,
        run_tool_fn: RunToolFn,
        send_control: SendControlFn,
        grounder: PrecisionGrounder | None = None,
    ) -> None:
        self.state = state
        self.generate_plan_fn = generate_plan_fn
        self.run_tool_fn = run_tool_fn
        self.send_control = send_control
        self.grounder = grounder

    async def plan_and_execute(self, goal: str, epoch_id: int) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        plan_id = f"plan_{uuid.uuid4().hex[:6]}"
        steps_ui: list[PlanStep] = []
        history_lines: list[str] = []
        plan_update = PlanUpdate(plan_id=plan_id, goal=goal, status="running", steps=steps_ui)

        await self.send_control("hud.status", {"state": "thinking", "message": f"视觉规划中：{goal}"})
        await self.send_control("plan.update", plan_update.model_dump())

        for iteration in range(1, self.MAX_ITERATIONS + 1):
            if not self.state.is_epoch_current(epoch_id):
                plan_update.status = "cancelled"
                await self.send_control("plan.update", plan_update.model_dump())
                return {"ok": False, "error": "interrupted", "completed_steps": len(history_lines)}

            # 1. Capture fresh 1:1 HD screenshot (with Set-of-Mark overlay) when available
            screen_jpeg = self.state.latest_jpeg
            som_legend = "(none)"
            if self.grounder is not None:
                hd = await self.grounder._fetch_hd_frame(roi=None, timeout_s=2.0)
                if hd is not None:
                    meta, raw_hd = hd
                    som_jpeg, _catalog, legend = render_som_image(raw_hd, meta, self.state.latest_ax)
                    screen_jpeg = som_jpeg
                    if legend:
                        som_legend = legend

            ax_summary = summarize_ax_tree(self.state.latest_ax, limit=55)
            prompt = ITERATIVE_CUA_PROMPT.format(
                goal=goal,
                mode=self.state.mode,
                screen_w=int(self.state.screen.width),
                screen_h=int(self.state.screen.height),
                som_legend=som_legend,
                ax_summary=ax_summary,
                history="\n".join(history_lines) if history_lines else "(none yet)",
            )

            raw = await self.generate_plan_fn(prompt, screen_jpeg)
            parsed = parse_plan_json(raw)
            if not parsed:
                plan_update.status = "failed"
                await self.send_control("plan.update", plan_update.model_dump())
                return {"ok": False, "error": "planner_parse_failed", "raw": raw[:200]}

            # Legacy batch-plan compatibility (used by mock provider & unit tests)
            if isinstance(parsed.get("steps"), list) and parsed["steps"]:
                return await self._execute_batch_plan(parsed, plan_id, goal, epoch_id)

            if parsed.get("done") is True:
                summary = str(parsed.get("summary") or f"已完成：{goal}")
                plan_update.status = "done"
                await self.send_control("plan.update", plan_update.model_dump())
                await self.send_control("hud.status", {"state": "idle", "message": summary, "agent_text": summary})
                return {
                    "ok": True,
                    "goal": goal,
                    "summary": summary,
                    "completed_steps": len(history_lines),
                }

            tool_name = str(parsed.get("tool", "")).strip()
            tool_args = dict(parsed.get("args") or {})
            step_title = str(parsed.get("step_title") or f"{tool_name}")

            step_item = PlanStep(id=str(iteration), title=step_title, status="in_progress")
            steps_ui.append(step_item)
            await self.send_control("plan.update", plan_update.model_dump())

            logger.info("CUA Step %d: %s -> %s(%s)", iteration, step_title, tool_name, tool_args)
            res = await self.run_tool_fn(tool_name, tool_args, epoch_id)

            if res.get("ok"):
                step_item.status = "done"
                step_item.source = str(res.get("source") or tool_name)
                history_lines.append(
                    f"{iteration}. [OK] {step_title} ({tool_name}) -> "
                    f"app={res.get('active_app', '?')}, ui_changed={res.get('ui_changed', '?')}"
                )
            else:
                err = str(res.get("error", "failed"))
                step_item.status = "failed"
                step_item.detail = err
                history_lines.append(f"{iteration}. [ERR] {step_title} ({tool_name}) -> {err}")

                if err in {"user_declined_confirmation", "stale_epoch", "interrupted", "blocked_in_guide_mode"}:
                    plan_update.status = "cancelled" if "interrupted" in err else "failed"
                    await self.send_control("plan.update", plan_update.model_dump())
                    return {"ok": False, "error": err, "completed_steps": len(history_lines)}

            await self.send_control("plan.update", plan_update.model_dump())
            # Give newly opened apps/menus a brief moment to paint before next HD observation
            await asyncio.sleep(0.28)

        plan_update.status = "done"
        await self.send_control("plan.update", plan_update.model_dump())
        return {"ok": True, "goal": goal, "completed_steps": len(history_lines), "note": "max_steps_reached"}

    async def _execute_batch_plan(
        self,
        parsed: dict[str, Any],
        plan_id: str,
        goal: str,
        epoch_id: int,
    ) -> dict[str, Any]:
        goal_title = str(parsed.get("goal") or goal)
        raw_steps = parsed["steps"]
        steps_ui = [
            PlanStep(
                id=str(s.get("id", idx + 1)),
                title=str(s.get("title", f"Step {idx + 1}")),
                status="pending",
            )
            for idx, s in enumerate(raw_steps)
        ]
        plan_update = PlanUpdate(plan_id=plan_id, goal=goal_title, status="running", steps=steps_ui)
        await self.send_control("plan.update", plan_update.model_dump())

        completed = 0
        for idx, step_spec in enumerate(raw_steps):
            if not self.state.is_epoch_current(epoch_id):
                plan_update.status = "cancelled"
                await self.send_control("plan.update", plan_update.model_dump())
                return {"ok": False, "error": "interrupted", "completed_steps": completed}

            tool_name = str(step_spec.get("tool", ""))
            tool_args = dict(step_spec.get("args") or {})
            steps_ui[idx].status = "in_progress"
            await self.send_control("plan.update", plan_update.model_dump())

            res = await self.run_tool_fn(tool_name, tool_args, epoch_id)
            if res.get("ok"):
                steps_ui[idx].status = "done"
                steps_ui[idx].source = str(res.get("source") or tool_name)
                completed += 1
            else:
                steps_ui[idx].status = "failed"
                steps_ui[idx].detail = str(res.get("error", "failed"))
                plan_update.status = "failed"
                await self.send_control("plan.update", plan_update.model_dump())
                await self.send_control(
                    "activity.event",
                    ActivityEvent(
                        id=f"ev_{uuid.uuid4().hex[:6]}",
                        role="system",
                        title=f"Plan stopped at step {idx + 1}",
                        detail=steps_ui[idx].detail,
                        badge="ERR",
                    ).model_dump(),
                )
                return {
                    "ok": False,
                    "error": steps_ui[idx].detail,
                    "completed_steps": completed,
                    "total_steps": len(raw_steps),
                }
            await self.send_control("plan.update", plan_update.model_dump())

        plan_update.status = "done"
        await self.send_control("plan.update", plan_update.model_dump())
        await self.send_control("hud.status", {"state": "idle", "message": f"已完成：{goal_title}"})
        return {
            "ok": True,
            "goal": goal_title,
            "completed_steps": completed,
            "total_steps": len(raw_steps),
        }


def parse_plan_json(text: str) -> dict[str, Any] | None:
    match = re.search(r"\{.*\}", text, flags=re.DOTALL)
    if not match:
        return None
    try:
        obj = json.loads(match.group(0))
    except json.JSONDecodeError:
        return None
    if not isinstance(obj, dict):
        return None
    if isinstance(obj.get("steps"), list) and obj["steps"]:
        return obj
    if "done" in obj or "tool" in obj:
        return obj
    return None
