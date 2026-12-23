# Skywatch Local Wire Protocol (v1)

Communication between `SkywatchApp` (Swift macOS shell) and `skywatch-brain` (Python sidecar) runs over a single localhost WebSocket:

```text
ws://127.0.0.1:<port>/ws?token=<ephemeral_hex_token>
```

## 1. Epoch & Staleness Semantics

Every stateful control message and binary media frame carries an `epoch_id` (`uint16` / `int`, monotonically increasing per session).

- `epoch_id` increments whenever:
  - the user presses `Esc` or moves the physical mouse during active execution (`user.interrupt`),
  - the user starts speaking (barge-in) or submits a new overriding text instruction,
  - the session mode switches or the user cancels a pending confirmation.
- Both Swift (`InputExecutor`) and Python (`SessionState`) reject or drop any `action.execute`, `confirm.request`, or stale tool result whose `epoch_id < current_epoch_id`.

## 2. Text Control Frames (UTF-8 JSON)

All JSON frames share a common envelope:

```json
{
  "type": "string",
  "epoch_id": 1,
  "ts_ms": 1766475600000,
  "payload": {}
}
```

### Swift -> Brain

| `type` | `payload` | Description |
| :--- | :--- | :--- |
| `session.hello` | `{ "screen": { "width": 1728, "height": 1117, "scale": 2.0 }, "provider": "gemini", "mode": "act", "pacing": "balanced" }` | Initial handshake & display logical geometry |
| `user.text` | `{ "text": "..." }` | Typed user command from HUD |
| `user.interrupt` | `{ "reason": "esc\|physical_mouse\|hud_stop\|barge_in" }` | Hard interrupt; Swift already bumped `epoch_id` |
| `ui.config` | `{ "provider": "gemini\|openai", "mode": "guide\|act", "pacing": "deliberate\|balanced\|fast", "mic_enabled": true, "screen_enabled": true }` | Live configuration update from HUD |
| `ax.snapshot` | `{ "app_name": "...", "bundle_id": "...", "window_title": "...", "window_frame": {...}, "elements": [ ... ] }` | Active window AXUIElement tree snapshot |
| `action.result` | `{ "action_id": "...", "ok": true, "error": null }` | Result of an executed OS action |
| `confirm.decision` | `{ "confirm_id": "...", "approved": true }` | User response to ConfirmSheet |

### Brain -> Swift

| `type` | `payload` | Description |
| :--- | :--- | :--- |
| `session.ready` | `{ "provider": "gemini", "available_providers": ["gemini", "openai"], "model": "..." }` | Brain ready acknowledgement |
| `hud.status` | `{ "state": "idle\|listening\|watching\|thinking\|acting\|confirming\|paused\|error", "message": "...", "transcript": "...", "agent_text": "...", "latency_ms": 120 }` | Live HUD state & captions |
| `overlay.draw` | `{ "items": [ { "id": "...", "kind": "box\|circle\|arrow\|cursor\|ripple\|badge", "x": 100, "y": 200, "w": 80, "h": 32, "to_x": null, "to_y": null, "label": "...", "color": "sky\|amber\|emerald\|rose", "ttl_ms": 3500 } ], "replace": false }` | Render overlay annotations in logical screen coordinates (top-left origin) |
| `overlay.clear` | `{ "ids": null }` | Clear specific overlay IDs or all overlays when `ids` is null |
| `action.execute` | `{ "action_id": "...", "kind": "click\|double_click\|right_click\|move\|drag\|scroll\|type_text\|hotkey\|open_app\|wait", "x": 100, "y": 200, "to_x": null, "to_y": null, "dx": 0, "dy": 0, "text": null, "keys": [], "app_name": null, "ms": 0, "preview_ms": 150 }` | Execute synthetic OS event if `epoch_id` matches |
| `confirm.request` | `{ "confirm_id": "...", "title": "...", "reason": "...", "risk": "high\|medium", "target_rect": { "x": 0, "y": 0, "w": 0, "h": 0 }, "action_summary": "..." }` | Show interactive confirmation gate on Overlay |
| `capture.request_hd` | `{ "request_id": "...", "roi": null \| { "x": 0, "y": 0, "w": 400, "h": 300 } }` | Request an on-demand 1:1 HD screenshot or ROI crop + fresh AX snapshot |
| `audio.flush` | `{}` | Immediately drop queued downlink TTS audio (on barge-in) |

## 3. Binary Media Frames

Every binary WebSocket frame starts with a 4-byte big-endian header:

```text
Byte 0: frame_type (uint8)
Byte 1: flags      (uint8)
Byte 2..3: epoch_id (uint16, big-endian)
Byte 4..N: payload
```

| `frame_type` | Direction | Payload Format |
| :--- | :--- | :--- |
| `0x01` | Swift -> Brain | Microphone audio: 16 kHz, 16-bit signed LE PCM, mono |
| `0x02` | Swift -> Brain | Live screen stream frame: throttled JPEG (max width 1280px, redaction applied) |
| `0x03` | Swift -> Brain | On-demand HD / ROI frame: UTF-8 JSON metadata header length (`uint16` BE) + JSON `{ "request_id", "origin_x", "origin_y", "logical_w", "logical_h" }` + JPEG bytes |
| `0x11` | Brain -> Swift | Agent voice output: 24 kHz, 16-bit signed LE PCM, mono |
