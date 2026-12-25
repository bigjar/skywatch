"""Freefall-grade streaming 1-line-per-command Computer-Use Engine powered by GPT-6.1 Terra / Gemini.

Key latency wins vs. blocking JSON tool-call loops:
1. 0ms capture wait: consumes the already-buffered ScreenCaptureKit frame in memory.
2. Direct #N AX element table: model emits `press #14` or `type #8 "你好"` with zero pixel guessing.
3. OpenAI Responses SSE (`stream=True`): each command line runs the exact millisecond its `\n` arrives
   while the model is still writing subsequent lines (up to 6 commands per turn).
4. Instant Commands (<5ms): high-frequency commands bypass the LLM entirely.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import time
import uuid
from collections.abc import AsyncIterator, Awaitable, Callable
from typing import Any

import httpx
from google import genai
from google.genai import types

from .app_policy import AppPermissionStore
from .audit import AuditLogger
from .config import Settings
from .dsl import GUIDE_ALLOWED_VERBS, SCREEN_CHANGING_VERBS, IncrementalLineParser, ParsedCommand
from .grounding import PrecisionGrounder
from .instant import match_instant_command
from .protocol import (
    ActionCommand,
    ActivityEvent,
    AppAuthRequest,
    AXElementNode,
    AXWindowSnapshot,
    ConfirmRequest,
    HDFrameMetadata,
    OverlayItem,
    PlanStep,
    PlanUpdate,
    WireRect,
)
from .safety import evaluate_action_safety
from .state import SessionState
from .stt import is_loopback_url

logger = logging.getLogger("skywatch.engine")

SendControlFn = Callable[[str, dict[str, Any]], Awaitable[None]]

STREAMING_SYSTEM_PROMPT = """You are Skywatch, an ultra-fast macOS desktop agent powered by GPT-6.1 Terra.
Reply with command lines ONLY: one command per line, NO prose, NO markdown, NO code fences.
Every line executes the exact millisecond its newline arrives while you keep writing!

Coordinates are on a 0..1000 normalized grid over the attached screenshot (0,0 top-left -> 1000,1000 bottom-right).

Commands:
open "AppName"               (open or bring forward a macOS app, e.g. open "移动办公", open "Safari", or open "https://...")
press #N                     (press numbered Accessibility element #N directly — preferred over pixel click!)
focus #N                     (focus numbered element #N)
type #N "text"               (focus element #N and input text safely, works for Chinese/CJK!)
click X Y [left|right] [x2]  (click 0..1000 normalized coordinates)
double X Y                   (double-click 0..1000 coordinates)
move X Y                     (move cursor)
drag X1 Y1 X2 Y2             (drag)
scroll X Y DX DY             (DY < 0 scrolls down, DY > 0 scrolls up)
type "text"                  (type into currently focused field; \\n for Enter)
press KEY[+KEY]              (e.g. press cmd+f, press return, press cmd+w)
wait MS                      (brief wait, e.g. wait 400)
inspect X Y W H              (zoom 1:1 Retina crop of region 0..1000 on next turn)
box #N "label"               (draw overlay highlight box around element #N)
box X Y W H "label"          (draw overlay box at 0..1000 rect)
spotlight #N "label"         (dim screen and spotlight element #N — great for Guide mode)
circle X Y R "label"         (draw pulsing circle)
arrow X1 Y1 X2 Y2 "label"    (draw curved arrow)
clear                        (clear all overlays)
say "简短中文语音/字幕回复"   (brief update shown to user)
done "简短中文完成总结"       (stop when task is complete or waiting for user reply)

Rules:
- Current Mode: {mode}
  - If mode == "guide": ONLY use box, spotlight, circle, arrow, clear, inspect, say, done. NEVER click, type, press, or open.
  - If mode == "background": Skywatch acts silently inside the target app via Accessibility + CGEventPostToPid WITHOUT moving the user's cursor or stealing focus!
    * Do NOT use `press cmd+space` or `press cmd+tab`.
    * Use `open "AppName"` once to attach to the target app in the background; the app stays behind the user's active window, so do NOT call `open` again on every turn.
    * Strongly prefer `press #N`, `focus #N`, `type #N "text"`, then `click X Y` / `scroll` / `press KEY`.
  - If mode == "act": Emit 1 to 6 confident commands per turn, then STOP so you receive the fresh screenshot.
- End your turn immediately after `open "..."` or any action that changes the screen significantly!
- Prefer `press #N` / `type #N "..."` whenever the target appears in the Accessibility Element Table.
- For apps like 移动办公 / 微信 / 飞书: once the app is open, use Cmd+F or click the search bar, type the contact name, select the contact, then type the message.
- Keep `say` and `done` concise and in Chinese when the user speaks Chinese.
- Never fabricate completion: only emit `done` once you visually verify the result or genuinely need user input.
"""


def format_numbered_ax_table(snapshot: AXWindowSnapshot | None, limit: int = 85) -> tuple[str, dict[int, AXElementNode]]:
    if not snapshot:
        return "(no active Accessibility snapshot)", {}

    lines = [f"Frontmost App: {snapshot.app_name} ({snapshot.bundle_id}) | Window: {snapshot.window_title}"]
    by_num: dict[int, AXElementNode] = {}
    for idx, el in enumerate(snapshot.elements[:limit], start=1):
        num = el.num if el.num is not None else idx
        by_num[num] = el
        role = el.role[2:].lower() if el.role.startswith("AX") else el.role.lower()
        label = el.display_label
        if not label and el.ancestor:
            label = f'(in "{el.ancestor}")'
        cx, cy = el.frame.center
        lines.append(f"#{num} [{role}] {label[:70]} @({int(cx)},{int(cy)})")
    return "\n".join(lines), by_num


class StreamingCUAEngine:
    """Streams line-by-line commands from GPT-6.1 Terra (OpenAI Responses SSE) or Gemini,
    executing each command as soon as its newline arrives.
    """

    MAX_TURNS = 8
    MAX_COMMANDS_PER_TURN = 6

    def __init__(
        self,
        settings: Settings,
        state: SessionState,
        grounder: PrecisionGrounder,
        send_control: SendControlFn,
        audit: AuditLogger | None = None,
        app_policy: AppPermissionStore | None = None,
        on_policy_changed: Callable[[], Awaitable[None]] | None = None,
    ) -> None:
        self.settings = settings
        self.state = state
        self.grounder = grounder
        self.send_control = send_control
        self.audit = audit
        self.app_policy = app_policy
        self.on_policy_changed = on_policy_changed
        self._http = httpx.AsyncClient(timeout=45.0)
        self._local_http = httpx.AsyncClient(timeout=90.0, trust_env=False, follow_redirects=False)

    async def aclose(self) -> None:
        await self._http.aclose()
        await self._local_http.aclose()

    async def run_dsl_lines(
        self,
        lines: str,
        epoch_id: int,
        overlay_only: bool = False,
    ) -> dict[str, Any]:
        """Executes raw DSL command lines (used by MCP server & instant shortcuts) through
        the exact same per-app authorization, safety gate, and Background/Act executor.
        """
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        parser = IncrementalLineParser()
        cmds = parser.feed(lines + ("\n" if not lines.endswith("\n") else "")) + parser.flush()
        if not cmds:
            return {"ok": False, "error": "no_valid_commands"}

        _, ax_map = format_numbered_ax_table(self.state.latest_ax)
        cap_rect = self.state.active_capture_rect or WireRect(
            x=0.0,
            y=0.0,
            w=self.state.screen.width,
            h=self.state.screen.height,
        )
        meta = HDFrameMetadata(
            request_id="dsl",
            origin_x=cap_rect.x,
            origin_y=cap_rect.y,
            logical_w=cap_rect.w,
            logical_h=cap_rect.h,
        )

        results: list[dict[str, Any]] = []
        for cmd in cmds:
            if not self.state.is_epoch_current(epoch_id):
                return {"ok": False, "error": "interrupted", "results": results}
            if overlay_only and cmd.verb not in GUIDE_ALLOWED_VERBS:
                return {
                    "ok": False,
                    "error": f"overlay_only_disallowed:{cmd.verb}",
                    "results": results,
                }
            if cmd.verb in {"say", "done"}:
                msg = str(cmd.args.get("text") or "")
                if msg:
                    await self.send_control("hud.status", {"state": "idle", "agent_text": msg, "message": msg})
                results.append({"cmd": cmd.raw_line.strip(), "ok": True})
                continue
            res = await self._execute_dsl_command(cmd, epoch_id, ax_map, meta)
            results.append({"cmd": cmd.raw_line.strip(), **res})
            if not res.get("ok"):
                return {"ok": False, "error": res.get("error"), "results": results}
            # Refresh ax_map if post_ax updated latest_ax
            _, ax_map = format_numbered_ax_table(self.state.latest_ax)
        return {"ok": True, "results": results}

    async def run_request(self, text: str, epoch_id: int) -> dict[str, Any]:
        started = time.perf_counter()
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        # 1. Instant Commands (<5ms, zero LLM call!)
        instant_cmds = match_instant_command(text)
        if instant_cmds:
            _, ax_map = format_numbered_ax_table(self.state.latest_ax)
            full_meta = HDFrameMetadata(
                request_id="instant",
                origin_x=0.0,
                origin_y=0.0,
                logical_w=self.state.screen.width,
                logical_h=self.state.screen.height,
            )
            for cmd in instant_cmds:
                res = await self._execute_dsl_command(cmd, epoch_id, ax_map, full_meta)
                if not res.get("ok"):
                    await self.send_control("hud.status", {"state": "paused", "message": f"未执行：{res.get('error')}"})
                    return res
            ms = int((time.perf_counter() - started) * 1000)
            await self.send_control(
                "hud.status",
                {
                    "state": "idle",
                    "message": f"即时完成 ({ms}ms)",
                    "agent_text": f"已执行：{text}",
                    "latency_ms": ms,
                    "metrics": self.state.metrics.to_dict(),
                },
            )
            return {"ok": True, "instant": True, "latency_ms": ms}

        # 2. Check model backend availability (Ollama local needs no cloud API key!)
        has_openai = bool(self.settings.openai_api_key.strip())
        has_gemini = bool(self.settings.gemini_api_key.strip())
        use_ollama = self.state.provider == "ollama" and bool(self.settings.skywatch_ollama_base_url.strip())
        if not has_openai and not has_gemini and not use_ollama:
            low = text.strip().lower()
            if low.startswith(("highlight ", "spotlight ")):
                is_spot = low.startswith("spotlight ")
                target = text.strip()[10:].strip()
                grounded = await self.grounder.ground(target=target)
                if grounded:
                    items = []
                    if is_spot:
                        items.append(
                            OverlayItem(
                                id=f"sp_{uuid.uuid4().hex[:6]}",
                                kind="spotlight",
                                x=grounded.rect.x,
                                y=grounded.rect.y,
                                w=grounded.rect.w,
                                h=grounded.rect.h,
                                color="emerald",
                                ttl_ms=5000,
                            ).model_dump()
                        )
                    items.append(
                        OverlayItem(
                            id=f"b_{uuid.uuid4().hex[:6]}",
                            kind="box",
                            x=grounded.rect.x,
                            y=grounded.rect.y,
                            w=grounded.rect.w,
                            h=grounded.rect.h,
                            label=grounded.matched_label,
                            color="emerald" if is_spot else "sky",
                            ttl_ms=5000,
                        ).model_dump()
                    )
                    await self.send_control("overlay.draw", {"items": items, "replace": False, "edge_state": "guiding"})
                    return {"ok": True, "source": grounded.source}
            msg = "尚未配置模型 API Key，请点击「立即配置」填写 OpenAI 或 Gemini Key。"
            await self.send_control("hud.status", {"state": "idle", "agent_text": msg, "message": msg})
            return {"ok": False, "error": "no_api_key"}

        # 3. Multi-turn streaming execution loop
        plan_id = f"plan_{uuid.uuid4().hex[:6]}"
        steps_ui: list[PlanStep] = []
        plan_update = PlanUpdate(plan_id=plan_id, goal=text, status="running", steps=steps_ui)
        history: list[str] = []
        pending_inspect_roi: WireRect | None = None

        await self.send_control("hud.status", {"state": "thinking", "message": f"正在处理：{text}"})
        await self.send_control("plan.update", plan_update.model_dump())

        for turn in range(1, self.MAX_TURNS + 1):
            if not self.state.is_epoch_current(epoch_id):
                plan_update.status = "cancelled"
                await self.send_control("plan.update", plan_update.model_dump())
                return {"ok": False, "error": "interrupted"}

            # Frame source: match the display containing the active window (critical for multi-monitor!)
            cap_rect = self.state.active_capture_rect or WireRect(
                x=0.0,
                y=0.0,
                w=self.state.screen.width,
                h=self.state.screen.height,
            )
            frame_jpeg = self.state.latest_jpeg
            frame_meta = HDFrameMetadata(
                request_id=f"live_t{turn}",
                origin_x=cap_rect.x,
                origin_y=cap_rect.y,
                logical_w=cap_rect.w,
                logical_h=cap_rect.h,
            )

            # If an explicit inspect ROI was requested OR the active window is on ANOTHER monitor,
            # fetch a fresh 1:1 capture of that exact display/ROI immediately!
            target_roi = pending_inspect_roi
            pending_inspect_roi = None
            if target_roi is None:
                target_roi = self._other_display_rect_for_active_window(cap_rect)

            if target_roi is not None:
                hd = await self.grounder._fetch_hd_frame(roi=target_roi, timeout_s=2.0)
                if hd is not None:
                    frame_meta, frame_jpeg = hd
                    if target_roi.w >= 800 and target_roi.h >= 600:
                        self.state.active_capture_rect = WireRect(
                            x=frame_meta.origin_x,
                            y=frame_meta.origin_y,
                            w=frame_meta.logical_w,
                            h=frame_meta.logical_h,
                        )

            ax_table_text, ax_map = format_numbered_ax_table(self.state.latest_ax)
            sys_prompt = STREAMING_SYSTEM_PROMPT.format(mode=self.state.mode)
            user_prompt = (
                f"User Request: {text}\n"
                f"Turn: {turn}/{self.MAX_TURNS}\n"
                f"Attached Image Region: origin=({int(frame_meta.origin_x)}, {int(frame_meta.origin_y)}), "
                f"size={int(frame_meta.logical_w)}x{int(frame_meta.logical_h)}\n\n"
                f"Accessibility Element Table:\n{ax_table_text}\n\n"
                f"History:\n" + ("\n".join(history[-12:]) if history else "(none yet)")
            )

            # Pipelined streaming: execute each parsed line as soon as \n arrives!
            cmd_queue: asyncio.Queue[ParsedCommand | None] = asyncio.Queue()
            turn_done_summary: str | None = None
            turn_aborted = False
            turn_executed = 0
            first_action_ms: int | None = None

            async def worker(
                q: asyncio.Queue[ParsedCommand | None] = cmd_queue,
                cur_turn: int = turn,
                cur_meta: HDFrameMetadata = frame_meta,
                cur_ax: dict[int, AXElementNode] = ax_map,
            ) -> None:
                nonlocal turn_done_summary, turn_aborted, turn_executed, pending_inspect_roi, first_action_ms
                while True:
                    cmd = await q.get()
                    if cmd is None:
                        break
                    if turn_aborted or not self.state.is_epoch_current(epoch_id):
                        continue
                    if turn_executed >= self.MAX_COMMANDS_PER_TURN and cmd.verb not in {"say", "done"}:
                        continue

                    if first_action_ms is None:
                        first_action_ms = int((time.perf_counter() - started) * 1000)

                    if cmd.verb == "done":
                        turn_done_summary = str(cmd.args.get("text") or f"已完成：{text}")
                        continue

                    if cmd.verb == "say":
                        msg = str(cmd.args.get("text") or "")
                        if msg:
                            await self.send_control(
                                "hud.status",
                                {"state": "acting", "agent_text": msg, "latency_ms": first_action_ms},
                            )
                        continue

                    if cmd.verb == "inspect":
                        pending_inspect_roi = self._grid_rect_to_logical(cmd.args, cur_meta)
                        history.append(f"Turn {cur_turn}: [OK] inspect {pending_inspect_roi.model_dump()}")
                        turn_executed += 1
                        continue

                    step_item = PlanStep(
                        id=f"{cur_turn}.{turn_executed + 1}",
                        title=cmd.raw_line.strip()[:48],
                        status="in_progress",
                    )
                    steps_ui.append(step_item)
                    await self.send_control("plan.update", plan_update.model_dump())

                    res = await self._execute_dsl_command(cmd, epoch_id, cur_ax, cur_meta)
                    turn_executed += 1

                    if res.get("ok"):
                        step_item.status = "done"
                        step_item.source = str(res.get("source") or cmd.verb)
                        history.append(
                            f"Turn {cur_turn}: [OK] {cmd.raw_line.strip()} "
                            f"(app={res.get('active_app', self.state.latest_ax.app_name if self.state.latest_ax else '?')}, "
                            f"ui_changed={res.get('ui_changed', True)})"
                        )
                    else:
                        err = str(res.get("error", "failed"))
                        step_item.status = "failed"
                        step_item.detail = err
                        history.append(f"Turn {cur_turn}: [ERR] {cmd.raw_line.strip()} -> {err}")
                        if err in {
                            "user_declined_confirmation",
                            "app_auth_denied",
                            "app_guide_only",
                            "stale_epoch",
                            "interrupted",
                            "blocked_in_guide_mode",
                        } or err.startswith("app_guide_only:"):
                            turn_aborted = True
                            turn_done_summary = f"已停止：{err}"

                    await self.send_control("plan.update", plan_update.model_dump())

            worker_task = asyncio.create_task(worker())
            parser = IncrementalLineParser()
            stream_err: str | None = None

            try:
                async for delta in self._stream_model_text(sys_prompt, user_prompt, frame_jpeg):
                    if not self.state.is_epoch_current(epoch_id) or turn_aborted:
                        break
                    for parsed in parser.feed(delta):
                        logger.info("DSL [turn=%d]: %s", turn, parsed.raw_line.strip())
                        await cmd_queue.put(parsed)
                        if parsed.verb in SCREEN_CHANGING_VERBS:
                            break
                for parsed in parser.flush():
                    if self.state.is_epoch_current(epoch_id) and not turn_aborted:
                        logger.info("DSL [turn=%d]: %s", turn, parsed.raw_line.strip())
                        await cmd_queue.put(parsed)
            except Exception as exc:
                stream_err = str(exc)
                logger.exception("Streaming CUA turn %d failed", turn)
            finally:
                await cmd_queue.put(None)
                await worker_task

            if stream_err:
                plan_update.status = "failed"
                await self.send_control("plan.update", plan_update.model_dump())
                await self.send_control("hud.status", {"state": "error", "message": f"模型流错误：{stream_err}"})
                return {"ok": False, "error": stream_err}

            if turn_done_summary is not None:
                plan_update.status = "cancelled" if turn_aborted else "done"
                await self.send_control("plan.update", plan_update.model_dump())
                total_ms = int((time.perf_counter() - started) * 1000)
                await self.send_control(
                    "hud.status",
                    {
                        "state": "paused" if turn_aborted else "idle",
                        "message": turn_done_summary,
                        "agent_text": turn_done_summary,
                        "latency_ms": first_action_ms or total_ms,
                        "metrics": self.state.metrics.to_dict(),
                    },
                )
                return {"ok": not turn_aborted, "summary": turn_done_summary, "turns": turn}

            if turn_executed == 0:
                # Model emitted nothing actionable; stop cleanly
                plan_update.status = "done"
                await self.send_control("plan.update", plan_update.model_dump())
                await self.send_control("hud.status", {"state": "idle", "message": "处理完成"})
                return {"ok": True, "turns": turn}

            # Brief settle for ScreenCaptureKit changed frame & fresh AX tree before next turn
            await asyncio.sleep(0.22)

        plan_update.status = "done"
        await self.send_control("plan.update", plan_update.model_dump())
        await self.send_control("hud.status", {"state": "idle", "message": "已达单次最大步数"})
        return {"ok": True, "turns": self.MAX_TURNS}

    async def _stream_model_text(
        self,
        sys_prompt: str,
        user_prompt: str,
        jpeg: bytes | None,
    ) -> AsyncIterator[str]:
        if self.state.provider == "ollama":
            async for chunk in self._stream_ollama(sys_prompt, user_prompt, jpeg):
                yield chunk
            return

        use_openai = (self.state.provider == "openai" and bool(self.settings.openai_api_key.strip())) or (
            not self.settings.gemini_api_key.strip()
        )
        if use_openai:
            async for chunk in self._stream_openai_responses(sys_prompt, user_prompt, jpeg):
                yield chunk
        else:
            async for chunk in self._stream_gemini(sys_prompt, user_prompt, jpeg):
                yield chunk

    async def _stream_ollama(
        self,
        sys_prompt: str,
        user_prompt: str,
        jpeg: bytes | None,
    ) -> AsyncIterator[str]:
        """Streams commands from a local OpenAI-compatible Ollama vision server."""
        base = self.settings.skywatch_ollama_base_url.strip().rstrip("/")
        url = f"{base}/chat/completions" if not base.endswith("/chat/completions") else base
        model = self.settings.skywatch_ollama_model.strip() or "qwen2.5vl:7b"

        user_content: list[dict[str, Any]] = [{"type": "text", "text": user_prompt}]
        if jpeg:
            b64 = base64.b64encode(jpeg).decode("ascii")
            user_content.append(
                {
                    "type": "image_url",
                    "image_url": {"url": f"data:image/jpeg;base64,{b64}"},
                }
            )

        body: dict[str, Any] = {
            "model": model,
            "messages": [
                {"role": "system", "content": sys_prompt},
                {"role": "user", "content": user_content},
            ],
            "stream": True,
            "temperature": 0.1,
            "max_tokens": 500,
        }

        client = self._local_http if is_loopback_url(url) else self._http
        try:
            async with client.stream("POST", url, json=body) as resp:
                if not resp.is_success:
                    err_body = (await resp.aread()).decode("utf-8", errors="ignore")[:240]
                    raise RuntimeError(f"Ollama HTTP {resp.status_code}: {err_body}")

                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    raw = line[5:].strip()
                    if raw == "[DONE]":
                        return
                    try:
                        event = json.loads(raw)
                    except json.JSONDecodeError:
                        continue
                    choices = event.get("choices") or []
                    if choices:
                        delta = (choices[0].get("delta") or {}).get("content")
                        if delta:
                            yield delta
        except httpx.ConnectError as exc:
            raise RuntimeError(
                f"无法连接本地 Ollama ({base})，请先启动 ollama serve 并确认已拉取模型 {model}"
            ) from exc

    async def _stream_openai_responses(
        self,
        sys_prompt: str,
        user_prompt: str,
        jpeg: bytes | None,
    ) -> AsyncIterator[str]:
        """Direct OpenAI Responses API SSE streaming (Freefall-style zero-SDK latency)."""
        user_parts: list[dict[str, Any]] = [{"type": "input_text", "text": user_prompt}]
        if jpeg:
            b64 = base64.b64encode(jpeg).decode("ascii")
            user_parts.append({"type": "input_image", "image_url": f"data:image/jpeg;base64,{b64}"})

        model = self.settings.skywatch_openai_vision_model
        body: dict[str, Any] = {
            "model": model,
            "instructions": sys_prompt,
            "input": [{"role": "user", "content": user_parts}],
            "stream": True,
            "store": False,
            "max_output_tokens": 500,
        }
        if model.startswith(("gpt-6", "gpt-5")):
            body["reasoning"] = {"effort": "none"}

        last_err: Exception | None = None
        for attempt in range(2):
            try:
                async with self._http.stream(
                    "POST",
                    "https://api.openai.com/v1/responses",
                    headers={"Authorization": f"Bearer {self.settings.openai_api_key}"},
                    json=body,
                ) as resp:
                    if not resp.is_success:
                        err_body = (await resp.aread()).decode("utf-8", errors="ignore")[:240]
                        raise RuntimeError(f"OpenAI Responses HTTP {resp.status_code}: {err_body}")

                    async for line in resp.aiter_lines():
                        if not line.startswith("data:"):
                            continue
                        raw = line[5:].strip()
                        if raw == "[DONE]":
                            return
                        try:
                            event = json.loads(raw)
                        except json.JSONDecodeError:
                            continue
                        ev_type = event.get("type")
                        if ev_type == "response.output_text.delta":
                            delta = event.get("delta")
                            if delta:
                                yield delta
                        elif ev_type == "response.completed":
                            return
                        elif ev_type in {"error", "response.failed"}:
                            raise RuntimeError(f"OpenAI Responses {ev_type}: {event.get('error')}")
                return
            except (httpx.ConnectError, httpx.RemoteProtocolError) as exc:
                last_err = exc
                if attempt == 0:
                    await asyncio.sleep(0.35)
                    continue
                raise
        if last_err:
            raise last_err

    async def _stream_gemini(
        self,
        sys_prompt: str,
        user_prompt: str,
        jpeg: bytes | None,
    ) -> AsyncIterator[str]:
        gclient = genai.Client(api_key=self.settings.gemini_api_key)
        contents: list[Any] = [user_prompt]
        if jpeg:
            contents.append(types.Part.from_bytes(data=jpeg, mime_type="image/jpeg"))

        stream = await gclient.aio.models.generate_content_stream(
            model=self.settings.skywatch_gemini_vision_model,
            contents=contents,
            config=types.GenerateContentConfig(
                system_instruction=sys_prompt,
                temperature=0.1,
                max_output_tokens=500,
            ),
        )
        async for chunk in stream:
            if chunk.text:
                yield chunk.text

    # MARK: - DSL Command Dispatch

    def _other_display_rect_for_active_window(self, current_capture: WireRect) -> WireRect | None:
        """If the frontmost window sits on a different display than `current_capture`, returns that display's global rect."""
        ax = self.state.latest_ax
        if not ax or not ax.window_frame:
            return None
        cx, cy = ax.window_frame.center
        inside_current = (
            current_capture.x <= cx <= current_capture.x + current_capture.w
            and current_capture.y <= cy <= current_capture.y + current_capture.h
        )
        if inside_current:
            return None
        for d in self.state.displays:
            if d.x <= cx <= d.x + d.width and d.y <= cy <= d.y + d.height:
                return WireRect(x=d.x, y=d.y, w=d.width, h=d.height)
        return ax.window_frame

    def _grid_point_to_logical(self, gx: float, gy: float, meta: HDFrameMetadata) -> tuple[float, float]:
        x = meta.origin_x + (max(0.0, min(1000.0, gx)) / 1000.0) * meta.logical_w
        y = meta.origin_y + (max(0.0, min(1000.0, gy)) / 1000.0) * meta.logical_h
        return x, y

    def _grid_rect_to_logical(self, args: dict[str, Any], meta: HDFrameMetadata) -> WireRect:
        x, y = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
        w = (max(1.0, min(1000.0, float(args["w"]))) / 1000.0) * meta.logical_w
        h = (max(1.0, min(1000.0, float(args["h"]))) / 1000.0) * meta.logical_h
        return WireRect(x=x, y=y, w=w, h=h)

    async def _execute_dsl_command(
        self,
        cmd: ParsedCommand,
        epoch_id: int,
        ax_map: dict[int, AXElementNode],
        meta: HDFrameMetadata,
    ) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

        verb = cmd.verb
        args = cmd.args

        # Overlay verbs (allowed in both Guide & Act modes)
        if verb == "clear":
            await self.send_control("overlay.clear", {"ids": None})
            return {"ok": True, "source": "overlay"}

        if verb in {"box", "spotlight", "circle"}:
            rect: WireRect | None = None
            label = args.get("label")
            if "num" in args and args["num"] in ax_map:
                el = ax_map[args["num"]]
                rect = el.frame
                label = label or el.display_label
                self.state.metrics.ax_hits += 1
            elif verb == "circle":
                cx, cy = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
                r = max(24.0, (float(args.get("r", 36.0)) / 1000.0) * meta.logical_w)
                item = OverlayItem(
                    id=f"c_{uuid.uuid4().hex[:6]}",
                    kind="circle",
                    x=cx,
                    y=cy,
                    w=r * 2,
                    h=r * 2,
                    label=label,
                    color="emerald",
                    ttl_ms=4800,
                )
                await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False, "edge_state": "guiding"})
                return {"ok": True, "source": "overlay"}
            else:
                rect = self._grid_rect_to_logical(args, meta)

            if not rect:
                return {"ok": False, "error": f"element_not_found:#{args.get('num')}"}

            items = []
            if verb == "spotlight":
                items.append(
                    OverlayItem(
                        id=f"sp_{uuid.uuid4().hex[:6]}",
                        kind="spotlight",
                        x=rect.x,
                        y=rect.y,
                        w=rect.w,
                        h=rect.h,
                        color="emerald",
                        ttl_ms=5000,
                    ).model_dump()
                )
            if verb == "circle":
                cx, cy = rect.center
                d = max(48.0, min(140.0, max(rect.w, rect.h) + 18.0))
                items.append(
                    OverlayItem(
                        id=f"c_{uuid.uuid4().hex[:6]}",
                        kind="circle",
                        x=cx,
                        y=cy,
                        w=d,
                        h=d,
                        label=label,
                        color="emerald",
                        ttl_ms=5000,
                    ).model_dump()
                )
            else:
                items.append(
                    OverlayItem(
                        id=f"b_{uuid.uuid4().hex[:6]}",
                        kind="box",
                        x=rect.x,
                        y=rect.y,
                        w=rect.w,
                        h=rect.h,
                        label=label,
                        color="emerald" if verb == "spotlight" else "sky",
                        ttl_ms=5000,
                    ).model_dump()
                )
            await self.send_control("overlay.draw", {"items": items, "replace": False, "edge_state": "guiding"})
            return {"ok": True, "source": "ax" if "num" in args else "overlay"}

        if verb == "arrow":
            sx, sy = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
            tx, ty = self._grid_point_to_logical(float(args["to_x"]), float(args["to_y"]), meta)
            item = OverlayItem(
                id=f"a_{uuid.uuid4().hex[:6]}",
                kind="arrow",
                x=sx,
                y=sy,
                to_x=tx,
                to_y=ty,
                label=args.get("label"),
                color="amber",
                ttl_ms=4800,
            )
            await self.send_control("overlay.draw", {"items": [item.model_dump()], "replace": False, "edge_state": "guiding"})
            return {"ok": True, "source": "overlay"}

        if verb == "wait":
            return await self._dispatch_os_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="wait", ms=int(args["ms"]), verify_after=False),
                epoch_id,
            )

        # Mutating verbs require ACT or BACKGROUND mode
        if self.state.mode not in {"act", "background"} and verb not in GUIDE_ALLOWED_VERBS:
            return {"ok": False, "error": "blocked_in_guide_mode"}

        if verb == "open":
            target = str(args["target"])
            if target.lower().startswith(("http://", "https://", "mailto:")):
                if not await self._confirm_if_needed("open_url", url=target, epoch_id=epoch_id):
                    return {"ok": False, "error": "user_declined_confirmation"}
                return await self._dispatch_os_action(
                    ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="open_url", url=target, verify_after=True),
                    epoch_id,
                )
            auth_err = await self._check_app_authorization(
                bundle_id="",
                app_name=target,
                action_summary=f"打开并操控应用：{target}",
                target_rect=None,
                epoch_id=epoch_id,
            )
            if auth_err:
                return {"ok": False, "error": auth_err}
            return await self._dispatch_os_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="open_app", app_name=target, verify_after=True),
                epoch_id,
            )

        # Skyfall-style per-app first-time authorization check before mutating the active/target app
        cur_bundle = self.state.latest_ax.bundle_id if self.state.latest_ax else ""
        cur_app = self.state.latest_ax.app_name if self.state.latest_ax else ""
        auth_err = await self._check_app_authorization(
            bundle_id=cur_bundle,
            app_name=cur_app,
            action_summary=cmd.raw_line.strip()[:80],
            target_rect=self.state.latest_ax.window_frame if self.state.latest_ax else None,
            epoch_id=epoch_id,
        )
        if auth_err:
            return {"ok": False, "error": auth_err}

        if verb in {"el_press", "el_focus", "el_type"}:
            num = int(args["num"])
            el = ax_map.get(num)
            label = el.display_label if el else f"#{num}"
            rect = el.frame if el else None
            self.state.metrics.ax_hits += 1

            check_kind = "click" if verb == "el_press" else ("type_text" if verb == "el_type" else "move")
            if not await self._confirm_if_needed(
                check_kind,
                target_label=label,
                target_rect=rect,
                text=args.get("text"),
                epoch_id=epoch_id,
            ):
                return {"ok": False, "error": "user_declined_confirmation"}

            res = await self._dispatch_os_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind=verb,  # type: ignore[arg-type]
                    element_num=num,
                    text=args.get("text"),
                    verify_after=(verb != "el_focus"),
                ),
                epoch_id,
            )
            res["source"] = "ax"
            return res

        if verb == "click":
            x, y = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
            btn = str(args.get("button", "left"))
            clicks = int(args.get("clicks", 1))
            kind = "right_click" if btn == "right" else ("double_click" if clicks >= 2 else "click")

            # Check if (x, y) lands inside a known AX button so safety catches "发送"/"Delete" clicks!
            hit_label, hit_rect = self._find_ax_at_point(x, y, ax_map)
            if not await self._confirm_if_needed(kind, target_label=hit_label, target_rect=hit_rect, epoch_id=epoch_id):
                return {"ok": False, "error": "user_declined_confirmation"}

            self.state.metrics.vision_hits += 1
            res = await self._dispatch_os_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind=kind,  # type: ignore[arg-type]
                    x=x,
                    y=y,
                    preview_ms=self.state.pacing_preview_ms(),
                    verify_after=True,
                ),
                epoch_id,
            )
            res["source"] = "terra"
            return res

        if verb == "move":
            x, y = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
            return await self._dispatch_os_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="move", x=x, y=y, verify_after=False),
                epoch_id,
            )

        if verb == "drag":
            sx, sy = self._grid_point_to_logical(float(args["x"]), float(args["y"]), meta)
            tx, ty = self._grid_point_to_logical(float(args["to_x"]), float(args["to_y"]), meta)
            return await self._dispatch_os_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="drag",
                    x=sx,
                    y=sy,
                    to_x=tx,
                    to_y=ty,
                    verify_after=True,
                ),
                epoch_id,
            )

        if verb == "scroll":
            x, y = self._grid_point_to_logical(float(args.get("x", 500)), float(args.get("y", 500)), meta)
            return await self._dispatch_os_action(
                ActionCommand(
                    action_id=f"act_{uuid.uuid4().hex[:8]}",
                    kind="scroll",
                    x=x,
                    y=y,
                    dx=float(args.get("dx", 0)),
                    dy=float(args.get("dy", -360)),
                    verify_after=False,
                ),
                epoch_id,
            )

        if verb == "type":
            text_val = str(args["text"])
            press_enter = text_val.endswith("\n")
            clean_text = text_val.rstrip("\n")
            if not await self._confirm_if_needed("type_text", text=clean_text, epoch_id=epoch_id):
                return {"ok": False, "error": "user_declined_confirmation"}
            res = await self._dispatch_os_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="type_text", text=clean_text, verify_after=True),
                epoch_id,
            )
            if res.get("ok") and press_enter:
                res = await self._dispatch_os_action(
                    ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="hotkey", keys=["return"], verify_after=True),
                    epoch_id,
                )
            return res

        if verb == "press":
            keys = [str(k) for k in args["keys"]]
            if not await self._confirm_if_needed("hotkey", keys=keys, epoch_id=epoch_id):
                return {"ok": False, "error": "user_declined_confirmation"}
            return await self._dispatch_os_action(
                ActionCommand(action_id=f"act_{uuid.uuid4().hex[:8]}", kind="hotkey", keys=keys, verify_after=True),
                epoch_id,
            )

        return {"ok": False, "error": f"unsupported_verb:{verb}"}

    def _find_ax_at_point(
        self,
        x: float,
        y: float,
        ax_map: dict[int, AXElementNode],
    ) -> tuple[str | None, WireRect | None]:
        best: AXElementNode | None = None
        best_area = float("inf")
        for el in ax_map.values():
            r = el.frame
            if r.x <= x <= r.x + r.w and r.y <= y <= r.y + r.h:
                area = r.w * r.h
                if area < best_area:
                    best = el
                    best_area = area
        if best:
            return best.display_label or best.role, best.frame
        return None, None

    async def _confirm_if_needed(
        self,
        kind: str,
        target_label: str | None = None,
        target_rect: WireRect | None = None,
        text: str | None = None,
        keys: list[str] | None = None,
        url: str | None = None,
        epoch_id: int = 0,
    ) -> bool:
        decision = evaluate_action_safety(
            kind=kind,
            target_label=target_label,
            text=text,
            keys=keys,
            url=url,
            ax_snapshot=self.state.latest_ax,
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
                self.audit.record("safety_confirm", {"confirm_id": confirm_id, "approved": approved})
            return approved and self.state.is_epoch_current(epoch_id)
        except (TimeoutError, asyncio.CancelledError):
            self.state.pending_confirms.pop(confirm_id, None)
            return False

    async def _check_app_authorization(
        self,
        bundle_id: str,
        app_name: str,
        action_summary: str,
        target_rect: WireRect | None,
        epoch_id: int,
    ) -> str | None:
        """Checks Skyfall-style per-app authorization whitelist before mutating an app.
        Returns None if allowed, or an error string if denied / guide_only.
        """
        if not self.settings.skywatch_require_app_auth or self.app_policy is None:
            return None
        if not bundle_id.strip() and not app_name.strip():
            return None

        status = self.app_policy.check(bundle_id, app_name)
        if status == "allowed":
            return None
        if status == "guide_only":
            return f"app_guide_only:{app_name or bundle_id}"

        if not self.state.is_epoch_current(epoch_id):
            return "stale_epoch"

        auth_id = f"auth_{uuid.uuid4().hex[:8]}"
        req = AppAuthRequest(
            auth_id=auth_id,
            bundle_id=bundle_id,
            app_name=app_name or bundle_id,
            action_summary=action_summary,
            target_rect=target_rect,
        )
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[str] = loop.create_future()
        self.state.pending_app_auths[auth_id] = fut
        await self.send_control("app_auth.request", req.model_dump())
        await self.send_control(
            "activity.event",
            ActivityEvent(
                id=f"ev_{uuid.uuid4().hex[:6]}",
                role="safety",
                title=f"请求操控应用：{req.app_name}",
                detail=action_summary,
                badge="APP AUTH",
            ).model_dump(),
        )
        try:
            decision = await asyncio.wait_for(fut, timeout=120.0)
        except (TimeoutError, asyncio.CancelledError):
            self.state.pending_app_auths.pop(auth_id, None)
            return "app_auth_denied"

        if not self.state.is_epoch_current(epoch_id):
            return "stale_epoch"

        if decision in {"allow_once", "always_allow", "guide_only"}:
            self.app_policy.record_decision(bundle_id, app_name, decision)  # type: ignore[arg-type]
            if self.on_policy_changed:
                await self.on_policy_changed()
        if self.audit:
            self.audit.record(
                "app_auth",
                {"bundle_id": bundle_id, "app_name": app_name, "decision": decision},
            )

        if decision in {"allow_once", "always_allow"}:
            return None
        if decision == "guide_only":
            return f"app_guide_only:{app_name or bundle_id}"
        return "app_auth_denied"

    async def _dispatch_os_action(self, cmd: ActionCommand, epoch_id: int) -> dict[str, Any]:
        if not self.state.is_epoch_current(epoch_id):
            return {"ok": False, "error": "stale_epoch"}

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

        out: dict[str, Any] = {
            "ok": bool(raw_res.get("ok", False)),
            "error": raw_res.get("error"),
            "ui_changed": bool(raw_res.get("ui_changed", False)),
        }
        if raw_res.get("output") is not None:
            out["output"] = raw_res["output"]
        if out["ok"]:
            self.state.metrics.actions_ok += 1

        post_ax_raw = raw_res.get("post_ax")
        if isinstance(post_ax_raw, dict):
            try:
                post_ax = AXWindowSnapshot.model_validate(post_ax_raw)
                self.state.latest_ax = post_ax
                if post_ax.pid:
                    self.state.target_pid = post_ax.pid
                out["active_app"] = post_ax.app_name
                out["window_title"] = post_ax.window_title
            except Exception as exc:
                logger.debug("post_ax parse error: %s", exc)

        if self.audit:
            self.audit.record(
                "dsl_action",
                {"kind": cmd.kind, "mode": cmd.execution_mode, "ok": out["ok"], "error": out.get("error")},
            )
        return out
