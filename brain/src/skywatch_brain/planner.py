from __future__ import annotations

import asyncio
import json
import re
import uuid
from collections.abc import Awaitable, Callable
from typing import Any

from .grounding import summarize_ax_tree
from .protocol import ActivityEvent, PlanStep, PlanUpdate
from .state import SessionState

PlannerGenerateFn = Callable[[str, bytes | None], Awaitable[str]]
SendControlFn = Callable[[str, dict[str, Any]], Awaitable[None]]
RunToolFn = Callable[[str, dict[str, Any], int], Awaitable[dict[str, Any]]]


PLANNER_PROMPT_TEMPLATE = """You are Skywatch Slow-Brain Planner for macOS.
Decompose the user's goal into a crisp, minimal sequence of executable steps (2 to 8 steps).

Current Mode: {mode}
- If mode == "guide": ONLY use overlay tools (`overlay_highlight`, `overlay_circle`, `overlay_arrow`, `overlay_spotlight`, `wait_ms`).
- If mode == "act": You may use desktop control AND hybrid macOS tools (`open_app`, `open_url`, `click_target`, `type_text`, `press_hotkey`, `scroll`, `clipboard_read`, `clipboard_write`, `run_applescript`, `overlay_highlight`, `wait_ms`).
Prefer fast hybrid tools (`open_url`, `open_app`, `run_applescript`) over blind multi-clicking whenever cleaner.

Active macOS Accessibility Tree:
{ax_summary}

User Goal:
{goal}

Return ONLY valid JSON matching this schema:
{{
  "goal": "short goal title",
  "steps": [
    {{
      "id": "1",
      "title": "short imperative step title (2-6 words)",
      "tool": "tool_name",
      "args": {{}}
    }}
  ]
}}
"""


class TaskPlanner:
    """Slow-Brain planner that decomposes multi-step goals, streams PlanUpdate to HUD, and self-heals on errors."""

    def __init__(
        self,
        state: SessionState,
        generate_plan_fn: PlannerGenerateFn,
        run_tool_fn: RunToolFn,
        send_control: SendControlFn,
    ) -> None:
        self.state = state
        self.generate_plan_fn = generate_plan_fn
        self.run_tool_fn = run_tool_fn
        self.send_control = send_control

    async def plan_and_execute(self, goal: str, epoch_id: int) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        await self.send_control("hud.status", {"state": "thinking", "message": f"Planning: {goal}"})
        ax_summary = summarize_ax_tree(self.state.latest_ax, limit=55)
        prompt = PLANNER_PROMPT_TEMPLATE.format(mode=self.state.mode, ax_summary=ax_summary, goal=goal)

        raw = await self.generate_plan_fn(prompt, self.state.latest_jpeg)
        parsed = parse_plan_json(raw)
        if not parsed:
            return {"ok": False, "error": "planner_parse_failed", "raw": raw[:240]}

        plan_id = f"plan_{uuid.uuid4().hex[:6]}"
        goal_title = str(parsed.get("goal") or goal)
        raw_steps = parsed.get("steps") or []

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
        results: list[dict[str, Any]] = []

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

            # One-shot self-healing retry if target wasn't located after a fresh UI settle
            if not res.get("ok") and str(res.get("error", "")).startswith("could_not_locate"):
                await asyncio.sleep(0.35)
                if self.state.is_epoch_current(epoch_id):
                    res = await self.run_tool_fn(tool_name, tool_args, epoch_id)

            results.append({"step": steps_ui[idx].title, "tool": tool_name, "result": res})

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
                    "results": results,
                }

            await self.send_control("plan.update", plan_update.model_dump())

        plan_update.status = "done"
        await self.send_control("plan.update", plan_update.model_dump())
        await self.send_control("hud.status", {"state": "idle", "message": f"Completed: {goal_title}"})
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
    if not isinstance(obj, dict) or not isinstance(obj.get("steps"), list) or not obj["steps"]:
        return None
    return obj
