# Skywatch

A commercial-grade, macOS-native real-time computer-use and visual-guidance desktop agent inspired by OpenAI Skydive, Freefall, and Skyfall.

## Highlights (v3.0)

### 1. Three Execution Modes (`macos/` — Swift / AppKit + SwiftUI)
- **引导 (Guide)**: Click-through multi-display overlays (boxes, circles, curved arrows, focus-dimming Spotlight) with zero OS input.
- **后台 (Background — `AX` + `CGEventPostToPid`)**: Acts silently inside the target app without moving your physical mouse pointer or stealing keyboard focus (`kAXPressAction`, `kAXSelectedTextAttribute`/`kAXValueAttribute`, and `CGEvent.postToPid` with AppKit window-routing fields `91/92`). Physical mouse work in other apps never triggers false interrupts while `Esc` stays an instant kill-switch.
- **操控 (Act / Drive)**: Full human-like cursor glide, IME-safe clipboard-preserving CJK typing, and instant `Esc` / physical mouse takeover interrupt.

### 2. Skyfall-Style Per-App First-Time Authorization Whitelist
- Before mutating any app for the first time, Skywatch pauses and displays a Liquid Glass authorization card: **「本次允许」 / 「始终允许」 / 「仅引导」 / 「取消」**.
- Decisions persist cleanly in `~/.skywatch/app_permissions.json` (`0600`) and can be modified or revoked anytime in **偏好设置 → 隐私与白名单**.
- Compositor-level `SCContentFilter` also excludes Skywatch overlays and privacy-blocked apps (1Password, Keychain Access, Bitwarden, etc.), while focused `AXSecureTextField` password fields are masked pre-encode.

### 3. Cloud + 100% Local Offline Stack + Local MCP Server (`skywatch-mcp`)
- **Cloud Streaming**: GPT-6.1 Terra (`/v1/responses` SSE with `reasoning.effort="none"`) & Gemini Vision streaming line-by-line DSL execution, plus fast Push-to-Talk (`gpt-4o-transcribe`).
- **Local Offline Ollama + Local Whisper STT**: Switch provider to **Ollama** (`http://127.0.0.1:11434/v1`, e.g., `qwen2.5vl:7b`) and STT to **Local Whisper** (`http://127.0.0.1:8178/v1/audio/transcriptions`, strictly loopback-only so audio never leaves your Mac).
- **Local MCP Server (`skywatch-mcp`)**: Exposes `skywatch_observe`, `skywatch_run_task`, `skywatch_act`, `skywatch_overlay`, `skywatch_set_mode`, and `skywatch_stop` over JSON-RPC 2.0 stdio to Claude Code, Codex CLI, and Cursor — routing through the live signed `Skywatch.app` session, Background executor, and per-app whitelist!

## Quick Start

```bash
# 1. Install Python Brain & MCP CLI
cd brain && uv sync --extra dev

# 2. Build, sign (Apple Development), and install to /Applications/Skywatch.app
cd .. && SKYWATCH_INSTALL_APPS=1 ./scripts/build_app.sh
open /Applications/Skywatch.app
```

## Connect Claude Code / Codex / Cursor via MCP

Make sure `/Applications/Skywatch.app` is running, then add `skywatch-mcp` to your MCP config:

```json
{
  "mcpServers": {
    "skywatch": {
      "command": "uv",
      "args": ["--directory", "/Users/wangjie/Documents/code/skywatch/brain", "run", "skywatch-mcp"]
    }
  }
}
```

## Testing & Verification

```bash
# Swift native macOS app
cd macos && swift build

# Python Brain + MCP unit & E2E tests + lint
cd brain && uv run pytest -v && uv run ruff check src tests
```
