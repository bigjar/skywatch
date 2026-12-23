# Skywatch

A macOS-native, real-time computer-use and visual-guidance desktop agent inspired by OpenAI Skydive.

## Architecture

Skywatch splits cleanly into two local processes communicating over an authenticated localhost WebSocket:

- **`macos/` (`SkywatchApp`, Swift / AppKit + SwiftUI)**
  - `ScreenCaptureKit` frame-diff screen streaming with `SCContentFilter` self-exclusion (overlay never feeds back into the model)
  - Pre-send `AXSecureTextField` redaction (masks focused password fields before JPEG encoding)
  - `AVAudioEngine` voice-processing I/O (hardware AEC) for full-duplex 16kHz mic uplink & 24kHz TTS downlink with instant barge-in flush
  - `AXUIElement` active-window accessibility tree snapshots
  - `CGEvent` synthetic input execution (tagged with a custom `eventSourceUserData` magic number)
  - Quartz Event Tap safety monitor: physical mouse takeover or `Esc` immediately bumps `epoch_id` and aborts queued actions
  - Full-screen transparent click-through `NSPanel` overlay (highlights, callout circles, arrows, labels, virtual cursor, click ripples, interactive Confirm card) + `Option+Space` floating command capsule HUD
- **`brain/` (`skywatch-brain`, Python 3.11 + `uv`)**
  - Authenticated local WebSocket bridge (`127.0.0.1`)
  - Pluggable live multimodal providers: **Gemini Live API** (default) and **OpenAI Realtime API** (switchable from HUD)
  - Dual-channel grounding: **L1** fast AX tree semantic matching (<50ms, zero tokens) + **L2** 1:1 HD screenshot / ROI vision grounding fallback
  - `epoch_id` staleness guard & risk-tiered safety confirmation policy

## Quick Start

1. Configure API keys:
   ```bash
   cp brain/.env.example brain/.env
   # Fill in GEMINI_API_KEY and/or OPENAI_API_KEY
   ```
2. Install Python dependencies:
   ```bash
   cd brain && uv sync --dev
   ```
3. Launch both Brain and macOS app:
   ```bash
   ./scripts/dev.sh
   ```
4. Grant macOS permissions when prompted (or via the in-app permission panel):
   - **Screen Recording** (ScreenCaptureKit)
   - **Accessibility** (AXUIElement + CGEvent + global safety monitor)
   - **Microphone** (voice steering)

## Shortcuts & Safety

- **`Option + Space`**: Toggle floating command capsule HUD
- **`Esc`** or **moving the physical mouse**: Immediately interrupts active actions, bumps `epoch_id`, and flushes TTS playback
- **Guide vs. Act Mode**: Switch between read-only Overlay guidance and active desktop control from the HUD
