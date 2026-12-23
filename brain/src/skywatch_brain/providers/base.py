from __future__ import annotations

from abc import ABC, abstractmethod
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Any

from ..protocol import HDFrameMetadata, WireRect


@dataclass
class ProviderCallbacks:
    on_audio_pcm16: Callable[[bytes], Awaitable[None]]
    on_agent_text: Callable[[str], Awaitable[None]]
    on_user_transcript: Callable[[str], Awaitable[None]]
    on_barge_in: Callable[[], Awaitable[None]]
    on_status: Callable[[str, str], Awaitable[None]]
    on_tool_call: Callable[[str, str, dict[str, Any]], Awaitable[dict[str, Any]]]


class LiveProvider(ABC):
    name: str = "base"
    model: str = ""

    @abstractmethod
    async def start(self, callbacks: ProviderCallbacks) -> None:
        ...

    @abstractmethod
    async def stop(self) -> None:
        ...

    @abstractmethod
    async def send_audio_pcm16(self, pcm_16khz: bytes) -> None:
        ...

    @abstractmethod
    async def send_video_jpeg(self, jpeg: bytes) -> None:
        ...

    @abstractmethod
    async def send_text(self, text: str, ax_summary: str | None = None) -> None:
        ...

    @abstractmethod
    async def interrupt(self, reason: str) -> None:
        ...

    @abstractmethod
    async def locate_in_hd_frame(
        self,
        jpeg: bytes,
        target: str,
        meta: HDFrameMetadata,
        som_legend: str = "",
    ) -> tuple[int | None, WireRect | None]:
        ...

    @abstractmethod
    async def generate_plan(self, prompt: str, jpeg: bytes | None = None) -> str:
        ...
