# Skywatch Local Wire Protocol (v2 — Commercial)

Communication between `SkywatchApp` (Swift macOS shell) and `skywatch-brain` (Python sidecar) runs over a single authenticated localhost WebSocket:

```text
ws://127.0.0.1:<port>/ws?token=<ephemeral_hex_token>
```

## 1. Epoch & Staleness Semantics

Every stateful control frame and binary media frame carries a monotonically increasing `epoch_id`.
- `epoch_id` increments on `Esc`, physical mouse takeover, HUD stop, voice barge-in, new user command, or mode switch.
- Any `action.execute`, `confirm.request`, or tool result with `epoch_id < current_epoch_id` is discarded immediately.

## 2. Text Control Frames (UTF-8 JSON)

Envelope:
```json
{ "type": "string", "epoch_id": 1, "ts_ms": 1766475600000, "payload": {} }
```

### Swift -> Brain

| `type` | `payload` | Description |
| :--- | :--- | :--- |
| `session.hello` | `{ "screen": {...}, "displays": [...], "provider": "gemini", "mode": "act", "pacing": "balanced" }` | Handshake with multi-display logical geometry |
| `user.text` | `{ "text": "...", "use_planner": false }` | Typed command from HUD (optionally forcing multi-step Planner) |
| `user.interrupt` | `{ "reason": "esc\|physical_mouse\|hud_stop\|barge_in" }` | Hard interrupt |
| `ui.config` | `{ "provider": "gemini\|openai", "mode": "guide\|act", "pacing": "deliberate\|balanced\|fast", "mic_enabled": true, "screen_enabled": true, "planner_enabled": true }` | Live session controls |
| `settings.get` | `{}` | Fetch redacted settings & diagnostics |
| `settings.update` | `{ "gemini_api_key": "...", "openai_api_key": "...", "default_provider": "...", "gemini_live_model": "...", "gemini_vision_model": "...", "openai_realtime_model": "...", "openai_vision_model": "...", "planner_enabled": true, "privacy_blocked_apps": [...] }` | Persist settings to `brain/.env` (chmod 600) and hot-reload providers |
| `ax.snapshot` | `{ "app_name": "...", "bundle_id": "...", "window_title": "...", "window_frame": {...}, "elements": [...] }` | Active window AXUIElement tree |
| `action.result` | `{ "action_id": "...", "ok": true, "error": null, "post_ax": {...}, "ui_changed": true, "output": null }` | Action result + closed-loop post-action observation |
| `confirm.decision` | `{ "confirm_id": "...", "approved": true }` | User confirmation response |

### Brain -> Swift

| `type` | `payload` | Description |
| :--- | :--- | :--- |
| `session.ready` | `{ "provider": "gemini", "available_providers": ["gemini", "openai"], "model": "...", "has_gemini_key": true, "has_openai_key": true, "planner_enabled": true }` | Handshake ack + capability flags |
| `settings.state` | `{ "has_gemini_key": true, "has_openai_key": false, "gemini_key_hint": "AIza...9x", "openai_key_hint": "", "default_provider": "gemini", "gemini_live_model": "...", "gemini_vision_model": "...", "openai_realtime_model": "...", "openai_vision_model": "...", "planner_enabled": true, "privacy_blocked_apps": [...], "audit_log_path": "..." }` | Redacted settings snapshot for Preferences UI |
| `hud.status` | `{ "state": "...", "message": "...", "transcript": "...", "agent_text": "...", "latency_ms": 120, "metrics": { "ax_hits": 4, "som_hits": 1, "vision_hits": 0, "frames_sent": 12, "actions_ok": 5 } }` | Live HUD state, captions, and diagnostics |
| `plan.update` | `{ "plan_id": "...", "goal": "...", "status": "running\|done\|failed\|cancelled", "steps": [ { "id": "1", "title": "...", "status": "pending\|in_progress\|done\|failed\|skipped", "detail": "...", "source": "ax\|som\|vision_hd\|applescript\|planner" } ] }` | Live Slow-Brain multi-step execution timeline |
| `activity.event` | `{ "id": "...", "ts_ms": 0, "role": "user\|agent\|tool\|safety\|system", "title": "...", "detail": "...", "badge": "AX\|SoM\|Confirm\|OK\|Err" }` | Structured event for HUD Activity Feed |
| `overlay.draw` | `{ "items": [...], "replace": false, "edge_state": "idle\|watching\|guiding\|acting\|confirming" }` | Multi-display overlay annotations & ambient edge glow |
| `overlay.clear` | `{ "ids": null }` | Clear overlays |
| `action.execute` | `{ "action_id": "...", "kind": "click\|double_click\|right_click\|move\|drag\|scroll\|type_text\|hotkey\|open_app\|open_url\|applescript\|clipboard_read\|clipboard_write\|wait", ... }` | Execute native macOS action + return closed-loop observation |
| `confirm.request` | `{ "confirm_id": "...", "title": "...", "reason": "...", "risk": "medium\|high", "target_rect": {...}, "action_summary": "..." }` | Show interactive confirmation gate |
| `capture.request_hd` | `{ "request_id": "...", "roi": null \| {...} }` | Request on-demand 1:1 HD / ROI screenshot + fresh AX snapshot |
| `audio.flush` | `{}` | Flush queued downlink TTS audio immediately |

## 3. Binary Media Frames

4-byte big-endian header: `[frame_type: uint8, flags: uint8, epoch_id: uint16]`:
- `0x01`: Mic PCM16 (16 kHz mono, Swift -> Brain)
- `0x02`: Live screen JPEG (Swift -> Brain)
- `0x03`: On-demand HD/ROI frame: `[meta_len: uint16 BE][meta JSON][JPEG bytes]` (Swift -> Brain)
- `0x11`: Agent TTS PCM16 (24 kHz mono, Brain -> Swift)
