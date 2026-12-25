from __future__ import annotations

import os
from pathlib import Path
from typing import Any, Literal

from pydantic_settings import BaseSettings, SettingsConfigDict

ENV_FILE_PATH = Path(__file__).resolve().parents[2] / ".env"

DEFAULT_PRIVACY_APPS = [
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.apple.keychainaccess",
    "com.bitwarden.desktop",
    "org.keepassxc.keepassxc",
]


def _mask_key(key: str) -> str:
    k = key.strip()
    if len(k) <= 8:
        return "••••" if k else ""
    return f"{k[:4]}••••{k[-4:]}"


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=str(ENV_FILE_PATH),
        env_file_encoding="utf-8",
        extra="ignore",
    )

    gemini_api_key: str = ""
    openai_api_key: str = ""

    skywatch_default_provider: Literal["gemini", "openai"] = "gemini"

    skywatch_gemini_live_model: str = "gemini-2.5-flash-native-audio-preview-09-2025"
    skywatch_gemini_vision_model: str = "gemini-2.5-flash"

    skywatch_openai_realtime_model: str = "gpt-realtime-2.1"
    skywatch_openai_vision_model: str = "gpt-6.1-terra"

    skywatch_planner_enabled: bool = True
    skywatch_privacy_blocked_apps: str = ",".join(DEFAULT_PRIVACY_APPS)

    skywatch_host: str = "127.0.0.1"
    skywatch_port: int = 8765
    skywatch_token: str = ""

    def available_providers(self) -> list[str]:
        providers: list[str] = []
        if self.gemini_api_key:
            providers.append("gemini")
        if self.openai_api_key:
            providers.append("openai")
        return providers

    def blocked_app_list(self) -> list[str]:
        return [
            item.strip()
            for item in self.skywatch_privacy_blocked_apps.split(",")
            if item.strip()
        ]

    def to_redacted_dict(self, audit_log_path: str) -> dict[str, Any]:
        return {
            "has_gemini_key": bool(self.gemini_api_key.strip()),
            "has_openai_key": bool(self.openai_api_key.strip()),
            "gemini_key_hint": _mask_key(self.gemini_api_key),
            "openai_key_hint": _mask_key(self.openai_api_key),
            "default_provider": self.skywatch_default_provider,
            "gemini_live_model": self.skywatch_gemini_live_model,
            "gemini_vision_model": self.skywatch_gemini_vision_model,
            "openai_realtime_model": self.skywatch_openai_realtime_model,
            "openai_vision_model": self.skywatch_openai_vision_model,
            "planner_enabled": self.skywatch_planner_enabled,
            "privacy_blocked_apps": self.blocked_app_list(),
            "audit_log_path": audit_log_path,
        }

    def apply_update(self, patch: dict[str, Any], persist: bool = True) -> bool:
        """Applies partial settings update and persists to brain/.env with 0600 permissions.
        Returns True if provider credentials or models changed and require a reconnect.
        """
        needs_reconnect = False

        if "gemini_api_key" in patch and patch["gemini_api_key"] is not None:
            new_val = str(patch["gemini_api_key"]).strip()
            if new_val != self.gemini_api_key:
                self.gemini_api_key = new_val
                needs_reconnect = True

        if "openai_api_key" in patch and patch["openai_api_key"] is not None:
            new_val = str(patch["openai_api_key"]).strip()
            if new_val != self.openai_api_key:
                self.openai_api_key = new_val
                needs_reconnect = True

        if (
            patch.get("default_provider") in {"gemini", "openai"}
            and patch["default_provider"] != self.skywatch_default_provider
        ):
            self.skywatch_default_provider = patch["default_provider"]
            needs_reconnect = True

        for key, attr in [
            ("gemini_live_model", "skywatch_gemini_live_model"),
            ("gemini_vision_model", "skywatch_gemini_vision_model"),
            ("openai_realtime_model", "skywatch_openai_realtime_model"),
            ("openai_vision_model", "skywatch_openai_vision_model"),
        ]:
            if patch.get(key):
                val = str(patch[key]).strip()
                if getattr(self, attr) != val:
                    setattr(self, attr, val)
                    needs_reconnect = True

        if "planner_enabled" in patch and patch["planner_enabled"] is not None:
            self.skywatch_planner_enabled = bool(patch["planner_enabled"])

        if "privacy_blocked_apps" in patch and isinstance(patch["privacy_blocked_apps"], list):
            cleaned = [str(x).strip() for x in patch["privacy_blocked_apps"] if str(x).strip()]
            self.skywatch_privacy_blocked_apps = ",".join(cleaned)

        if persist:
            self.save_env_file()
        return needs_reconnect

    def save_env_file(self, path: Path | None = None) -> None:
        target = path or ENV_FILE_PATH
        lines = [
            "# Managed by Skywatch Preferences (0600)",
            f"GEMINI_API_KEY={self.gemini_api_key}",
            f"OPENAI_API_KEY={self.openai_api_key}",
            f"SKYWATCH_DEFAULT_PROVIDER={self.skywatch_default_provider}",
            f"SKYWATCH_GEMINI_LIVE_MODEL={self.skywatch_gemini_live_model}",
            f"SKYWATCH_GEMINI_VISION_MODEL={self.skywatch_gemini_vision_model}",
            f"SKYWATCH_OPENAI_REALTIME_MODEL={self.skywatch_openai_realtime_model}",
            f"SKYWATCH_OPENAI_VISION_MODEL={self.skywatch_openai_vision_model}",
            f"SKYWATCH_PLANNER_ENABLED={'true' if self.skywatch_planner_enabled else 'false'}",
            f"SKYWATCH_PRIVACY_BLOCKED_APPS={self.skywatch_privacy_blocked_apps}",
            f"SKYWATCH_HOST={self.skywatch_host}",
            f"SKYWATCH_PORT={self.skywatch_port}",
            "",
        ]
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("\n".join(lines), encoding="utf-8")
        try:
            os.chmod(target, 0o600)
        except OSError:
            pass
