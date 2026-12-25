"""Incremental 1-command-per-line DSL parser for ultra-low-latency streaming execution.

Grammar (coordinates are on a 0..1000 normalized grid over the attached screenshot):
    open "移动办公" | open "https://example.com"
    press #N | click #N | focus #N | type #N "text"
    click X Y [left|right] [x2]
    double X Y
    move X Y
    drag X1 Y1 X2 Y2
    scroll X Y DX DY
    type "text"
    press KEY[+KEY]
    wait MS
    inspect X Y W H
    box X Y W H ["label"] | box #N ["label"]
    spotlight #N ["label"] | spotlight X Y W H ["label"]
    circle X Y R ["label"] | circle #N ["label"]
    arrow X1 Y1 X2 Y2 ["label"]
    clear
    say "short reply"
    done "summary"
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any

GUIDE_ALLOWED_VERBS = {
    "box",
    "spotlight",
    "circle",
    "arrow",
    "clear",
    "inspect",
    "say",
    "done",
    "wait",
}

SCREEN_CHANGING_VERBS = {"open", "inspect", "done"}

_QUOTED_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
_ELEM_RE = re.compile(r"^#(\d{1,5})\b(.*)$")
_NUM_RE = re.compile(r"-?\d+(?:\.\d+)?")
_BULLET_RE = re.compile(r"^(?:[-*•]\s+|\d+[.)]\s+)")


@dataclass
class ParsedCommand:
    verb: str
    args: dict[str, Any]
    raw_line: str


def _unescape(s: str) -> str:
    return (
        s.replace("\\n", "\n")
        .replace("\\t", "\t")
        .replace('\\"', '"')
        .replace("\\\\", "\\")
    )


def _extract_quoted(s: str) -> tuple[str | None, str]:
    # Normalize curly/smart quotes
    norm = s.replace("\u201c", '"').replace("\u201d", '"')
    m = _QUOTED_RE.search(norm)
    if not m:
        return None, norm.strip()
    text = _unescape(m.group(1))
    remainder = (norm[: m.start()] + " " + norm[m.end() :]).strip()
    return text, remainder


def _extract_nums(s: str) -> list[float]:
    return [float(x) for x in _NUM_RE.findall(s)]


def parse_command_line(raw: str) -> ParsedCommand | None:
    line = raw.strip()
    if not line or line.startswith(("```", "#", "//")):
        return None

    line = _BULLET_RE.sub("", line).strip()
    if line.startswith("`") and line.endswith("`") and len(line) >= 2:
        line = line[1:-1].strip()
    if not line:
        return None

    parts = line.split(None, 1)
    verb = parts[0].lower().rstrip("(:")
    rest = parts[1].strip() if len(parts) > 1 else ""

    # Normalize common aliases
    alias_map = {
        "double_click": "double",
        "doubleclick": "double",
        "dblclick": "double",
        "right_click": "right_click",
        "rightclick": "right_click",
        "hotkey": "press",
        "key": "press",
        "sleep": "wait",
        "highlight": "box",
        "finish": "done",
        "write": "type",
    }
    verb = alias_map.get(verb, verb)

    if verb == "clear":
        return ParsedCommand("clear", {}, raw)

    if verb in {"say", "done"}:
        text, rem = _extract_quoted(rest)
        val = text if text is not None else rem
        return ParsedCommand(verb, {"text": val}, raw)

    if verb == "open":
        text, rem = _extract_quoted(rest)
        target = (text if text is not None else rem).strip()
        if not target:
            return None
        return ParsedCommand("open", {"target": target}, raw)

    if verb == "wait":
        nums = _extract_nums(rest)
        ms = int(nums[0]) if nums else 400
        return ParsedCommand("wait", {"ms": max(50, min(ms, 8000))}, raw)

    if verb in {"press", "click", "focus", "type"}:
        em = _ELEM_RE.match(rest)
        if em:
            num = int(em.group(1))
            tail = em.group(2).strip()
            if verb == "type":
                text, rem = _extract_quoted(tail)
                val = text if text is not None else rem
                if not val:
                    return None
                return ParsedCommand("el_type", {"num": num, "text": val}, raw)
            if verb == "focus":
                return ParsedCommand("el_focus", {"num": num}, raw)
            return ParsedCommand("el_press", {"num": num}, raw)

    if verb == "type":
        text, rem = _extract_quoted(rest)
        val = text if text is not None else rem
        if not val:
            return None
        return ParsedCommand("type", {"text": val}, raw)

    if verb == "press":
        combo = rest.strip().strip('"').strip("'")
        if not combo:
            return None
        keys = [k.strip().lower() for k in re.split(r"[+\s]+", combo) if k.strip()]
        if not keys:
            return None
        return ParsedCommand("press", {"keys": keys}, raw)

    if verb == "right_click":
        nums = _extract_nums(rest)
        if len(nums) >= 2:
            return ParsedCommand("click", {"x": nums[0], "y": nums[1], "button": "right", "clicks": 1}, raw)
        return None

    if verb == "click":
        nums = _extract_nums(rest)
        if len(nums) >= 2:
            lower = rest.lower()
            button = "right" if "right" in lower else "left"
            clicks = 2 if ("x2" in lower or "double" in lower) else 1
            return ParsedCommand("click", {"x": nums[0], "y": nums[1], "button": button, "clicks": clicks}, raw)
        return None

    if verb == "double":
        nums = _extract_nums(rest)
        if len(nums) >= 2:
            return ParsedCommand("click", {"x": nums[0], "y": nums[1], "button": "left", "clicks": 2}, raw)
        return None

    if verb == "move":
        nums = _extract_nums(rest)
        if len(nums) >= 2:
            return ParsedCommand("move", {"x": nums[0], "y": nums[1]}, raw)
        return None

    if verb == "drag":
        nums = _extract_nums(rest)
        if len(nums) >= 4:
            return ParsedCommand(
                "drag",
                {"x": nums[0], "y": nums[1], "to_x": nums[2], "to_y": nums[3]},
                raw,
            )
        return None

    if verb == "scroll":
        nums = _extract_nums(rest)
        if len(nums) >= 4:
            return ParsedCommand("scroll", {"x": nums[0], "y": nums[1], "dx": nums[2], "dy": nums[3]}, raw)
        if len(nums) == 2:
            return ParsedCommand("scroll", {"x": 500.0, "y": 500.0, "dx": nums[0], "dy": nums[1]}, raw)
        if len(nums) == 1:
            return ParsedCommand("scroll", {"x": 500.0, "y": 500.0, "dx": 0.0, "dy": nums[0]}, raw)
        return None

    if verb == "inspect":
        nums = _extract_nums(rest)
        if len(nums) >= 4:
            return ParsedCommand(
                "inspect",
                {"x": nums[0], "y": nums[1], "w": nums[2], "h": nums[3]},
                raw,
            )
        return None

    if verb in {"box", "spotlight", "circle"}:
        label, without_label = _extract_quoted(rest)
        em = _ELEM_RE.match(without_label)
        if em:
            return ParsedCommand(verb, {"num": int(em.group(1)), "label": label}, raw)
        nums = _extract_nums(without_label)
        if verb == "circle" and len(nums) >= 2:
            r = nums[2] if len(nums) >= 3 else 36.0
            return ParsedCommand("circle", {"x": nums[0], "y": nums[1], "r": r, "label": label}, raw)
        if verb in {"box", "spotlight"} and len(nums) >= 4:
            return ParsedCommand(
                verb,
                {"x": nums[0], "y": nums[1], "w": nums[2], "h": nums[3], "label": label},
                raw,
            )
        return None

    if verb == "arrow":
        label, without_label = _extract_quoted(rest)
        nums = _extract_nums(without_label)
        if len(nums) >= 4:
            return ParsedCommand(
                "arrow",
                {"x": nums[0], "y": nums[1], "to_x": nums[2], "to_y": nums[3], "label": label},
                raw,
            )
        return None

    return None


class IncrementalLineParser:
    """Feeds streaming token deltas and emits ParsedCommands the instant each newline lands."""

    def __init__(self) -> None:
        self._buf = ""
        self._in_think = False

    def feed(self, delta: str) -> list[ParsedCommand]:
        self._buf += delta
        out: list[ParsedCommand] = []
        while "\n" in self._buf:
            line, self._buf = self._buf.split("\n", 1)
            cmd = self._process_line(line)
            if cmd is not None:
                out.append(cmd)
        return out

    def flush(self) -> list[ParsedCommand]:
        if not self._buf.strip():
            self._buf = ""
            return []
        line = self._buf
        self._buf = ""
        cmd = self._process_line(line)
        return [cmd] if cmd is not None else []

    def _process_line(self, line: str) -> ParsedCommand | None:
        stripped = line.strip()
        if "<think>" in stripped:
            self._in_think = True
        if self._in_think:
            if "</think>" in stripped:
                self._in_think = False
                after = stripped.split("</think>", 1)[1].strip()
                return parse_command_line(after) if after else None
            return None
        return parse_command_line(stripped)
