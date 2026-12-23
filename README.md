# Skywatch

A commercial-grade, macOS-native real-time computer-use and visual-guidance desktop agent inspired by OpenAI Skydive.

## Highlights (v1.0)

### Product, UI & Interaction (`macos/` — Swift 6 / AppKit + SwiftUI)
- **Liquid Glass Progressive HUD (`Option + Space`)**: Native `NSVisualEffectView` floating capsule that collapses to a sleek status pill or expands into a Command & Plan Studio with live acoustic RMS orb, prompt suggestions, step timeline, activity feed, and grounding telemetry.
- **Multi-Display Visual Overlays**: Independent full-screen click-through `NSPanel` per connected display supporting luminous highlight boxes, numbered step badges, pulsing callout circles, curved arrows, focus-dimming **Spotlight** cutouts, smooth virtual cursor, click ripples, and **Ambient Screen Edge Glow** for peripheral live awareness.
- **First-Run Onboarding Wizard & 4-Tab Preferences Studio (`⌘,`)**: Guided macOS permission setup, in-app API key configuration (persisted locally to `brain/.env` with `0600` permissions + hot-reload), privacy app exclusion list, and grounding diagnostics.
- **Tactile Feedback & Instant Safety Takeover**: Subtle optional macOS sound cues, interactive keyboard-accelerated Confirm cards (`Return` to approve / `Esc` to cancel), and a Quartz Event Tap that detects physical mouse takeover or `Esc` in milliseconds while ignoring Skywatch's own magic-tagged synthetic events.

### Intelligence & macOS Execution Engine (`brain/` — Python 3.11 + `uv`)
- **Dual Real-Time Multimodal Providers**: Switch live between **Gemini Live API** (WebSocket native audio + video + tools) and **OpenAI Realtime API** (with 16kHz→24kHz PCM resampler and bounded **sliding-window screen-frame pruning** to prevent context blowup).
- **Fast / Slow Dual-Brain Architecture**: Fast Live Brain handles full-duplex voice, barge-in, visual guidance, and quick actions; Slow-Brain **TaskPlanner** decomposes complex multi-step workflows, streams real-time progress to the HUD timeline, and performs self-healing retries.
- **Two-Stage Precision Grounding**:
  - **L1 (<50ms, zero tokens)**: Semantic + CJK-aware matching against active `AXUIElement` tree.
  - **L2 (Set-of-Mark + 1:1 HD / ROI)**: Annotates on-demand 1:1 Retina captures with numbered `[1]..[N]` SoM tags for high-precision clicking on Chrome, Electron, and 4K UIs.
- **Closed-Loop Verification & IME-Safe Hybrid Control**:
  - Every UI mutation waits for settle and returns post-action AX tree & `ui_changed` status.
  - Non-ASCII / Chinese text uses clipboard-preserving `Cmd+V` injection (zero IME garbling).
  - Hybrid native tools (`open_url`, `open_app`, `clipboard_read/write`, safety-gated `run_applescript`) complete system tasks in a single step.
- **Privacy & Audit**: Compositor-level `SCContentFilter` excludes Skywatch's own windows **plus** privacy-blocked apps (1Password, Keychain Access, Bitwarden, etc.), focused `AXSecureTextField` password boxes are masked pre-encode, and all actions/confirmations log to `~/.skywatch/audit.jsonl`.

## Quick Start

```bash
# 1. Install Python Brain dependencies
cd brain && uv sync --extra dev

# 2. Launch Skywatch (auto-opens Onboarding Wizard to grant permissions & enter API keys)
cd .. && ./scripts/dev.sh
```

Or build the standalone native `.app` bundle:
```bash
./scripts/build_app.sh
open build/Skywatch.app
```

## Testing & Verification

```bash
# Swift native macOS app
cd macos && swift build

# Python Brain unit, grounding, planner, safety, and WebSocket E2E tests
cd brain && uv run pytest -v && uv run ruff check src tests
```
