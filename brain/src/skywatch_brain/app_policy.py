"""Skyfall-style per-app first-time authorization whitelist store.

Before Skywatch mutates an app for the first time, it checks this store:
- "always_allow" (persisted in ~/.skywatch/app_permissions.json, 0600): allow automatically.
- "guide_only" (persisted): block mutations; allow overlay guidance only.
- "allow_once" (session memory only): allow for the current session without persisting.
- "deny": reject the current action without persisting.
- Unknown app: returns "ask" so the macOS Overlay prompts the user.
"""

from __future__ import annotations

import json
import logging
import os
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Literal

logger = logging.getLogger("skywatch.app_policy")

DEFAULT_PERMISSIONS_PATH = Path.home() / ".skywatch" / "app_permissions.json"

AppDecision = Literal["allow_once", "always_allow", "guide_only", "deny"]
CheckResult = Literal["allowed", "guide_only", "ask"]


@dataclass
class AppPermissionRecord:
    bundle_id: str
    app_name: str
    decision: Literal["always_allow", "guide_only"]
    updated_at: int

    def to_dict(self) -> dict[str, Any]:
        return {
            "bundle_id": self.bundle_id,
            "app_name": self.app_name,
            "decision": self.decision,
            "updated_at": self.updated_at,
        }


def normalize_app_key(bundle_id: str | None, app_name: str | None = None) -> str:
    bid = (bundle_id or "").strip().lower()
    if bid:
        return bid
    name = (app_name or "").strip().lower()
    return f"app:{name}" if name else ""


class AppPermissionStore:
    def __init__(self, path: Path | None = None) -> None:
        self.path = path or DEFAULT_PERMISSIONS_PATH
        self._persisted: dict[str, AppPermissionRecord] = {}
        self._session_allow_once: set[str] = set()
        self.load()

    def load(self) -> None:
        self._persisted.clear()
        if not self.path.exists():
            return
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            apps = raw.get("apps", {}) if isinstance(raw, dict) else {}
            if not isinstance(apps, dict):
                return
            for key, item in apps.items():
                if not isinstance(item, dict):
                    continue
                decision = item.get("decision")
                if decision not in {"always_allow", "guide_only"}:
                    continue
                norm = str(key).strip().lower()
                if not norm:
                    continue
                self._persisted[norm] = AppPermissionRecord(
                    bundle_id=str(item.get("bundle_id") or norm),
                    app_name=str(item.get("app_name") or norm),
                    decision=decision,
                    updated_at=int(item.get("updated_at") or 0),
                )
        except Exception as exc:
            logger.warning("Failed to load app permissions from %s: %s", self.path, exc)

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "version": 1,
            "apps": {k: rec.to_dict() for k, rec in sorted(self._persisted.items())},
        }
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
        tmp.replace(self.path)

    def check(self, bundle_id: str | None, app_name: str | None = None) -> CheckResult:
        keys = [k for k in (normalize_app_key(bundle_id, None), normalize_app_key(None, app_name)) if k]
        if not keys:
            return "allowed"

        for k in keys:
            if k in self._session_allow_once:
                return "allowed"
            rec = self._persisted.get(k)
            if rec:
                return "allowed" if rec.decision == "always_allow" else "guide_only"
        return "ask"

    def record_decision(
        self,
        bundle_id: str | None,
        app_name: str | None,
        decision: AppDecision,
    ) -> None:
        key = normalize_app_key(bundle_id, app_name)
        if not key:
            return

        if decision == "allow_once":
            self._session_allow_once.add(key)
            if app_name:
                self._session_allow_once.add(normalize_app_key(None, app_name))
            return

        if decision == "deny":
            return

        if decision in {"always_allow", "guide_only"}:
            self._session_allow_once.discard(key)
            rec = AppPermissionRecord(
                bundle_id=(bundle_id or "").strip() or key,
                app_name=(app_name or "").strip() or (bundle_id or key),
                decision=decision,
                updated_at=int(time.time()),
            )
            self._persisted[key] = rec
            self.save()

    def remove(self, bundle_id: str) -> bool:
        key = bundle_id.strip().lower()
        self._session_allow_once.discard(key)
        removed = self._persisted.pop(key, None) is not None
        if removed:
            self.save()
        return removed

    def list_entries(self) -> list[dict[str, Any]]:
        entries = sorted(
            self._persisted.values(),
            key=lambda r: (r.app_name.lower(), r.bundle_id.lower()),
        )
        return [r.to_dict() for r in entries]
