---
name: agy-ptt
description: Enable, run, or stop zero-gap raw-audio voice input (ring-buffer Tap-to-Commit / Push-to-Talk via Right Option) using the local agy-ptt daemon, kqueue watcher, Stop-hook watchdog, and random-access ring-buffer slicing (--timeline, --slice, --expand). Use whenever the user asks to turn on/off voice ("开语音", "关语音", "start/stop ptt") or when an agy-ptt --wait-next background task wakes you up with new audio clip path(s).
---

# agy-ptt (Zero-Gap Ring-Buffer & Tap-to-Commit Voice Inbox)

`agy-ptt` (installed on `PATH` at `~/.local/bin/agy-ptt` → `~/Desktop/agy-ptt/agy-ptt`) continuously records 16kHz mono PCM into a fixed-size rolling ring buffer (`~/Desktop/agy-ptt/ring/`, capped at 10 min ≈ 19 MB) and appends committed clips to `~/Desktop/agy-ptt/inbox.jsonl`.

- **Tap Right Command (`右 ⌘`, `<0.4s`) — "Voice Enter"**: speak naturally without holding any key, then tap `右 ⌘` once when finished (auto-trims leading silence & stray clicks, keeps `0.55s` pre-roll / `0.55s` post-roll; `右 ⌘ + <key>` shortcuts are automatically ignored).
- **Hold Right Command (`右 ⌘`, `≥0.4s`) — Push-to-Talk**: commits the exact hold span (+ `0.55s` pre-roll / `0.55s` post-roll).
- **On-demand alternative (`agy-ptt --daemon`)**: use instead of `--ring` if the user is on AirPods/Bluetooth and doesn't want the mic open continuously.
- **Stop-hook watchdog**: `~/.gemini/config/hooks.json` → `~/Desktop/agy-ptt/ptt-stop-hook.py` automatically ensures `--ring` and `--wait-next` stay alive while this conversation owns voice focus.
- **Single-session focus handoff**: running `agy-ptt --init-session <conv_id>` in a new conversation cleanly transfers voice focus away from any previously active conversation so two conversations never fight over the same tap.

## Starting Voice Mode in Any Conversation

Use the current `Conversation ID` (from `<user_information>`) as `<conv_id>`:

1. Check if the recorder daemon is already running (`pgrep -f "agy-ptt --(ring|daemon)"`). If not running, start it with `run_command(..., IsDaemon=true, WaitMsBeforeAsync=1500)`:
   ```bash
   agy-ptt --ring
   ```
2. Claim voice focus for this conversation (sets cursor to inbox EOF and cleanly releases any previous conversation):
   ```bash
   agy-ptt --init-session <conv_id>
   ```
3. Arm the background inbox watcher (`IsDaemon=false`, `WaitMsBeforeAsync=500`, omit `NotificationTimeoutSeconds`):
   ```bash
   agy-ptt --wait-next --session <conv_id>
   ```
4. End the turn normally so the prompt stays free for typing/images.

## Handling a Wakeup

When `--wait-next` finishes:

- If its output has **no file paths** (e.g., stderr says session deactivated / transferred to another conversation), do **not** re-arm — simply stay quiet or briefly note voice focus moved.
- Otherwise, immediately call `read_file` on **every** returned audio path (in order) to listen directly to the raw audio.
- Unless the user asked to turn voice off, **re-arm `--wait-next`** (`IsDaemon=false, WaitMsBeforeAsync=500`) right away — if more clips were queued while you listened, drain them too.
- **Self-healing cutoffs / missed taps** (when `--ring` is active):
  - Clipped start/end → expand from ring buffer and `read_file` the new slice:
    ```bash
    agy-ptt --expand <clip_path> --before 3 --after 2
    ```
  - User forgot to tap earlier → inspect compact ASCII speech timeline first (never dump the whole ring buffer!), then slice only the needed window:
    ```bash
    agy-ptt --timeline --last 60
    agy-ptt --slice --from <start_ts> --to <end_ts>
    ```

## Stopping Voice Mode

When the user asks to turn voice off ("关语音", "停掉监听", "stop ptt"):

1. Release this session's active marker & cursor (disables the `Stop` hook watchdog):
   ```bash
   agy-ptt --stop-session <conv_id>
   ```
2. Kill any active `--wait-next` background task via `manage_task`.
3. Stop the recorder daemon (`agy-ptt --stop-daemon` or kill its background task) if the user isn't using voice in another conversation.
