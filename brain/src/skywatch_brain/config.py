from __future__ import annotations

from pathlib import Path
from typing import Literal

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=str(Path(__file__).resolve().parents[2] / ".env"),
        env_file_encoding="utf-8",
        extra="ignore",
    )

    gemini_api_key: str = ""
    openai_api_key: str = ""

    skywatch_default_provider: Literal["gemini", "openai"] = "gemini"

    skywatch_gemini_live_model: str = "gemini-2.5-flash-native-audio-preview-09-2025"
    skywatch_gemini_vision_model: str = "gemini-2.5-flash"

    skywatch_openai_realtime_model: str = "gpt-realtime"
    skywatch_openai_vision_model: str = "gpt-4.1"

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
