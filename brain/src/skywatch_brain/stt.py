"""Fast Push-to-Talk speech-to-text (OpenAI gpt-4o-transcribe / Gemini fallback)."""

from __future__ import annotations

import logging

import httpx
from google import genai
from google.genai import types

from .config import Settings

logger = logging.getLogger("skywatch.stt")


async def transcribe_ptt_wav(
    wav_bytes: bytes,
    settings: Settings,
    language: str = "zh",
) -> str:
    """Transcribes a clean Push-to-Talk WAV recording with minimal latency."""
    if not wav_bytes:
        return ""

    if settings.openai_api_key:
        try:
            async with httpx.AsyncClient(timeout=20.0) as client:
                resp = await client.post(
                    "https://api.openai.com/v1/audio/transcriptions",
                    headers={"Authorization": f"Bearer {settings.openai_api_key}"},
                    data={
                        "model": "gpt-4o-transcribe",
                        "language": language,
                        "prompt": "macOS 桌面语音指令，常见中文软件名如 移动办公、微信、飞书、备忘录、浏览器、访达。",
                    },
                    files={"file": ("ptt.wav", wav_bytes, "audio/wav")},
                )
                resp.raise_for_status()
                text = str(resp.json().get("text", "")).strip()
                logger.info("PTT STT (gpt-4o-transcribe): %s", text)
                return text
        except Exception as exc:
            logger.warning("OpenAI PTT STT failed: %s", exc)

    if settings.gemini_api_key:
        try:
            gclient = genai.Client(api_key=settings.gemini_api_key)
            resp = await gclient.aio.models.generate_content(
                model=settings.skywatch_gemini_vision_model,
                contents=[
                    types.Part.from_bytes(data=wav_bytes, mime_type="audio/wav"),
                    "Transcribe this short macOS voice command accurately in its spoken language. Return ONLY the transcript text.",
                ],
            )
            text = (resp.text or "").strip()
            logger.info("PTT STT (gemini): %s", text)
            return text
        except Exception as exc:
            logger.warning("Gemini PTT STT failed: %s", exc)

    return ""
