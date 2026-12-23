from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from .protocol import AXWindowSnapshot

HIGH_RISK_TARGET_PATTERNS = [
    r"\b(delete|remove|erase|trash|empty trash|format|destroy|revoke)\b",
    r"\b(send|submit|publish|post|tweet|reply all|broadcast)\b",
    r"\b(pay|checkout|purchase|buy now|place order|transfer|wire|confirm payment)\b",
    r"(删除|永久删除|清空废纸篓|移到废纸篓|发送|群发|发布|提交订单|支付|付款|转账|确认付款)",
]

HIGH_RISK_TEXT_PATTERNS = [
    r"\brm\s+-[a-zA-Z]*[rf]",
    r"\bsudo\s+",
    r"\bmkfs\b",
    r"\bdd\s+if=",
    r"curl\s+.*\|\s*(sh|bash|zsh)",
    r"\bchmod\s+-R\s+777\b",
    r"\bdrop\s+(table|database)\b",
]

HIGH_RISK_APPLESCRIPT_PATTERNS = [
    r"\bdo\s+shell\s+script\b",
    r"\bdelete\b",
    r"\bempty\s+trash\b",
    r"\bsend\b",
    r"\bkeystroke\b",
]

MEDIUM_RISK_HOTKEYS = {
    frozenset({"cmd", "q"}),
    frozenset({"cmd", "w"}),
    frozenset({"cmd", "backspace"}),
    frozenset({"cmd", "delete"}),
}

SEND_APPS = {
    "mail",
    "messages",
    "slack",
    "discord",
    "wechat",
    "telegram",
    "whatsapp",
    "feishu",
    "lark",
}


@dataclass
class SafetyDecision:
    risk: Literal["low", "medium", "high"]
    requires_confirm: bool
    title: str
    reason: str
    action_summary: str


def evaluate_action_safety(
    kind: str,
    target_label: str | None = None,
    text: str | None = None,
    keys: list[str] | None = None,
    url: str | None = None,
    script: str | None = None,
    ax_snapshot: AXWindowSnapshot | None = None,
    model_flagged: bool = False,
    pacing: str = "balanced",
) -> SafetyDecision:
    app_name = (ax_snapshot.app_name if ax_snapshot else "").lower()
    summary = _build_summary(kind, target_label, text, keys, url, script)

    # 1. Dangerous AppleScript inspection
    if kind == "applescript" and script:
        for pat in HIGH_RISK_APPLESCRIPT_PATTERNS:
            if re.search(pat, script, flags=re.IGNORECASE):
                return SafetyDecision(
                    risk="high",
                    requires_confirm=True,
                    title="Confirm AppleScript Execution",
                    reason="This AppleScript executes shell commands, modifies files, or sends data.",
                    action_summary=summary,
                )

    # 2. Non-web URL scheme protection
    if kind == "open_url" and url:
        lower_url = url.strip().lower()
        if not lower_url.startswith(("https://", "http://")):
            return SafetyDecision(
                risk="high",
                requires_confirm=True,
                title="Confirm External URL Scheme",
                reason="Opening a non-HTTP(S) URL scheme can trigger local system handlers.",
                action_summary=summary,
            )

    # 3. Dangerous terminal / SQL text injection
    if kind == "type_text" and text:
        for pat in HIGH_RISK_TEXT_PATTERNS:
            if re.search(pat, text, flags=re.IGNORECASE):
                return SafetyDecision(
                    risk="high",
                    requires_confirm=True,
                    title="Confirm High-Risk Command",
                    reason="Text contains a potentially destructive shell or database command.",
                    action_summary=summary,
                )

    # 4. High-risk target clicks (delete, send, pay, publish)
    if kind in {"click", "double_click"} and target_label:
        for pat in HIGH_RISK_TARGET_PATTERNS:
            if re.search(pat, target_label, flags=re.IGNORECASE):
                return SafetyDecision(
                    risk="high",
                    requires_confirm=True,
                    title="Confirm Sensitive Action",
                    reason=f"Target '{target_label}' looks like an irreversible or external-impact action.",
                    action_summary=summary,
                )

    # 5. High-risk hotkeys (send message in chat/mail or delete/quit)
    if kind == "hotkey" and keys:
        norm = frozenset(k.lower().strip() for k in keys)
        if (
            norm in {frozenset({"cmd", "return"}), frozenset({"cmd", "enter"})}
            and any(app in app_name for app in SEND_APPS)
        ):
            return SafetyDecision(
                risk="high",
                requires_confirm=True,
                title="Confirm Sending Message",
                reason=f"Shortcut Cmd+Return in {ax_snapshot.app_name if ax_snapshot else 'app'} may send an external message.",
                action_summary=summary,
            )
        if norm in MEDIUM_RISK_HOTKEYS:
            return SafetyDecision(
                risk="medium",
                requires_confirm=(pacing != "fast") or model_flagged,
                title="Confirm Window/Delete Shortcut",
                reason="This keyboard shortcut closes an app/window or deletes selected items.",
                action_summary=summary,
            )

    # 6. Model explicitly requested confirmation
    if model_flagged:
        return SafetyDecision(
            risk="medium",
            requires_confirm=True,
            title="Confirm Agent Action",
            reason="Skywatch flagged this action for your approval before executing.",
            action_summary=summary,
        )

    return SafetyDecision(
        risk="low",
        requires_confirm=False,
        title="",
        reason="",
        action_summary=summary,
    )


def _build_summary(
    kind: str,
    target_label: str | None,
    text: str | None,
    keys: list[str] | None,
    url: str | None = None,
    script: str | None = None,
) -> str:
    if kind == "type_text":
        preview = (text or "")[:80]
        return f'type_text("{preview}")'
    if kind == "hotkey":
        return f"hotkey({'+'.join(keys or [])})"
    if kind == "open_url":
        return f"open_url({(url or '')[:80]})"
    if kind == "applescript":
        return f"applescript({(script or '')[:90]})"
    if target_label:
        return f"{kind} -> {target_label}"
    return kind
