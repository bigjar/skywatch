"""Fast Push-to-Talk speech-to-text with OpenAI, Gemini, and loopback-only Local Whisper."""

from __future__ import annotations

import logging
from urllib.parse import urlparse

import httpx
from google import genai
from google.genai import types

from .config import Settings

logger = logging.getLogger("skywatch.stt")

LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}


def is_loopback_url(url: str) -> bool:
    """Strictly validates that a local Whisper / Ollama endpoint targets loopback only."""
    try:
        parsed = urlparse(url.strip())
    except Exception:
        return False
    if parsed.scheme not in {"http", "https"}:
        return False
    host = (parsed.hostname or "").lower()
    return host in LOOPBACK_HOSTS


async def transcribe_local_whisper(
    wav_bytes: bytes,
    whisper_url: str,
    language: str = "zh",
) -> str:
    """Posts WAV bytes to a loopback-only local whisper.cpp / faster-whisper server.
    Audio never leaves this Mac (rejects non-loopback hosts, disables redirects & proxies).
    """
    if not is_loopback_url(whisper_url):
        raise ValueError(
            f"Refused non-loopback local Whisper URL for privacy: {whisper_url}"
        )

    async with httpx.AsyncClient(
        timeout=25.0,
        follow_redirects=False,
        trust_env=False,
    ) as client:
        resp = await client.post(
            whisper_url.strip(),
            data={
                "language": language,
                "response_format": "json",
            },
            files={"file": ("ptt.wav", wav_bytes, "audio/wav")},
        )
        resp.raise_for_status()
        ctype = resp.headers.get("content-type", "").lower()
        if "application/json" in ctype:
            data = resp.json()
            text = str(data.get("text", "")).strip()
        else:
            text = resp.text.strip()
        logger.info("PTT STT (whisper_local): %s", text)
        return text


async def transcribe_ptt_wav(
    wav_bytes: bytes,
    settings: Settings,
    language: str = "zh",
) -> str:
    """Transcribes a clean Push-to-Talk WAV recording with minimal latency."""
    if not wav_bytes:
        return ""

    stt_mode = settings.skywatch_stt_mode

    # Explicit local Whisper OR Ollama offline mode without cloud keys
    prefer_local_whisper = stt_mode == "whisper_local" or (
        stt_mode == "auto"
        and settings.skywatch_default_provider == "ollama"
        and not settings.openai_api_key.strip()
        and not settings.gemini_api_key.strip()
    )

    if prefer_local_whisper:
        try:
            return await transcribe_local_whisper(
                wav_bytes,
                settings.skywatch_whisper_local_url,
                language=language,
            )
        except ValueError:
            raise
        except Exception as exc:
            logger.warning("Local Whisper PTT STT failed: %s", exc)
            if stt_mode == "whisper_local":
                return ""

    if stt_mode in {"auto", "openai"} and settings.openai_api_key.strip():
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

    if stt_mode in {"auto", "gemini"} and settings.gemini_api_key.strip():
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

    # Last-resort loopback Whisper attempt in auto mode
    if stt_mode == "auto" and is_loopback_url(settings.skywatch_whisper_local_url):
        try:
            return await transcribe_local_whisper(
                wav_bytes,
                settings.skywatch_whisper_local_url,
                language=language,
            )
        except Exception as exc:
            logger.debug("Auto fallback local Whisper unavailable: %s", exc)

    return ""
