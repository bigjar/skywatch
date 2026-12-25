"""Zero-LLM (<5ms) instant command matcher for high-frequency Chinese & English desktop actions."""

from __future__ import annotations

import re

from .dsl import ParsedCommand

# Connectors indicating a multi-step task that MUST go to the LLM planner rather than instant open
_MULTI_STEP_HINTS = (
    "然后",
    "并且",
    "并",
    "再",
    "给",
    "发",
    "查",
    "搜",
    "找",
    "写",
    "新建",
    "创建",
    "and ",
    "then ",
    "to ",
    "search ",
    "send ",
    "message ",
)


def match_instant_command(text: str) -> list[ParsedCommand] | None:
    raw = text.strip().rstrip("。！!.,，?")
    if not raw or len(raw) > 48:
        return None
    low = raw.lower()

    # Clear overlays
    if low in {"clear", "清除", "清除标注", "清屏", "去掉红框", "取消高亮"}:
        return [ParsedCommand("clear", {}, raw)]

    # Scroll commands
    if low in {"scroll down", "往下滚", "向下滚", "往下滑", "向下滑", "向下翻页", "往下翻"}:
        return [ParsedCommand("scroll", {"x": 500.0, "y": 500.0, "dx": 0.0, "dy": -420.0}, raw)]
    if low in {"scroll up", "往上滚", "向上滚", "往上滑", "向上滑", "向上翻页", "往上翻"}:
        return [ParsedCommand("scroll", {"x": 500.0, "y": 500.0, "dx": 0.0, "dy": 420.0}, raw)]

    # Browser / app shortcuts
    shortcut_map: dict[tuple[str, ...], list[str]] = {
        ("next tab", "下一个标签", "下一个标签页", "切换下一个标签"): ["ctrl", "tab"],
        ("previous tab", "prev tab", "上一个标签", "上一个标签页"): ["ctrl", "shift", "tab"],
        ("new tab", "新建标签", "新建标签页"): ["cmd", "t"],
        ("zoom in", "放大", "放大一点"): ["cmd", "="],
        ("zoom out", "缩小", "缩小一点"): ["cmd", "-"],
        ("copy", "复制"): ["cmd", "c"],
        ("paste", "粘贴"): ["cmd", "v"],
        ("undo", "撤销"): ["cmd", "z"],
        ("select all", "全选"): ["cmd", "a"],
        ("refresh", "刷新", "刷新页面"): ["cmd", "r"],
        ("back", "后退", "上一页"): ["cmd", "["],
    }
    for phrases, keys in shortcut_map.items():
        if low in phrases:
            return [ParsedCommand("press", {"keys": keys}, raw)]

    # Simple single-app open ("打开微信", "打开 Safari", "open Notes")
    m_zh = re.match(r"^(?:打开|启动|切到|切换到)\s*(.+?)(?:这个)?(?:app|应用|软件)?$", raw, flags=re.IGNORECASE)
    if m_zh:
        app = m_zh.group(1).strip()
        if app and not any(h in raw for h in _MULTI_STEP_HINTS):
            return [ParsedCommand("open", {"target": app}, raw)]

    m_en = re.match(r"^(?:open|launch|switch to)\s+(.+)$", raw, flags=re.IGNORECASE)
    if m_en:
        target = m_en.group(1).strip()
        if target and not any(h in low for h in _MULTI_STEP_HINTS):
            return [ParsedCommand("open", {"target": target}, raw)]

    return None
