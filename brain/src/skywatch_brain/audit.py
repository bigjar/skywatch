from __future__ import annotations

import json
import time
from pathlib import Path
from typing import Any


class AuditLogger:
    """Append-only structured JSONL audit log for all Skywatch actions and safety gates."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or (Path.home() / ".skywatch" / "audit.jsonl")
        self.path.parent.mkdir(parents=True, exist_ok=True)

    def record(self, event_type: str, data: dict[str, Any]) -> None:
        entry = {
            "ts_ms": int(time.time() * 1000),
            "event": event_type,
            **data,
        }
        try:
            with self.path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError:
            pass
