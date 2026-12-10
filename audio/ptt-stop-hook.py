#!/usr/bin/env python3
"""Antigravity Stop hook: keeps agy-ptt --wait-next (and daemon) armed while PTT is active for this conversation."""

import json
import os
import subprocess
import sys


def is_running(pattern: str) -> bool:
    proc = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True)
    return proc.returncode == 0 and bool(proc.stdout.strip())


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        print("{}")
        return

    conv_id = str(payload.get("conversationId") or "").strip()
    reason = str(payload.get("terminationReason") or "")
    continuation_active = bool(payload.get("continuationActive", False))

    # Only enforce on normal turn completion; never fight Esc/errors or loop
    if not conv_id or reason != "NO_TOOL_CALL" or continuation_active:
        print("{}")
        return

    marker = f"/tmp/agy-ptt-active.{conv_id}"
    if not os.path.exists(marker):
        print("{}")
        return

    managed_by_app = is_running(r"AgySense\.app/Contents/MacOS/AgySense")
    privacy_paused = os.path.exists("/tmp/agy-screen-paused")
    need_daemon = (not managed_by_app) and (not privacy_paused) and (not is_running(r"agy-ptt --(ring|daemon)"))
    need_watcher = not is_running(f"agy-ptt --wait-next --session {conv_id}")

    if not need_daemon and not need_watcher:
        print("{}")
        return

    steps = []
    if need_daemon:
        steps.append(
            "1) Restart recorder daemon with run_command (IsDaemon=true, WaitMsBeforeAsync=1500): "
            "agy-ptt --ring"
        )
    if need_watcher:
        steps.append(
            f"{'2' if need_daemon else '1'}) Re-arm inbox watcher with run_command "
            f"(IsDaemon=false, WaitMsBeforeAsync=500): "
            f"agy-ptt --wait-next --session {conv_id}"
        )

    out = {
        "decision": "continue",
        "reason": (
            f"Voice PTT mode is active for conversation {conv_id}. "
            + " ".join(steps)
            + " Then end the turn."
        ),
    }
    print(json.dumps(out))


if __name__ == "__main__":
    main()
