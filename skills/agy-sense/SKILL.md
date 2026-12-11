---
name: agy-sense
description: Zero-gap macOS audio + hardware HEVC screen + Accessibility ring buffers for Antigravity. Use whenever voice mode is active, when an agy-ptt --wait-next wakeup delivers an audio clip, or when the user asks about what is/was on their screen ("look at this", "what did I just highlight", "how should I reply to that message").
---

# agy-sense (Audio + Screen + AX Ring Buffers)

`AgySense.app` runs in the macOS menu bar (`LSUIElement`, ~25-50 MB RAM total) and maintains two rolling ring buffers aligned on the same Unix epoch clock under `AGY_SENSE_DIR` (default `~/Library/Application Support/AgySense`; rolling `ring/` folders are excluded from Time Machine/iCloud backups):

- **Audio Ring (`agy-ptt`)**: 10-min 16 kHz mono PCM (`~/Library/Application Support/AgySense/audio/ring/`, ~19 MB). Tap the configured voice hotkey (default `Right ⌘`, customizable from the menu bar or `~/.config/agy-sense/config.json`) `<0.4s` as Voice Enter or hold `≥0.4s` for Push-to-Talk.
- **System Audio Ring (`agy-screen` via ScreenCaptureKit)**: 10-min 16 kHz mono PCM of system playback (`~/Library/Application Support/AgySense/audio/system-ring/`, ~19 MB, no BlackHole or extra permissions needed; toggleable from the menu bar). Query mic, system, or time-aligned mixed audio with `--source mic|system|mix`.
- **Screen + AX Ring (`agy-screen`)**: 3-hour / 500 MB cap hardware HEVC fragmented `.mp4` chunks (`~/Library/Application Support/AgySense/screen/ring/`) from the active display under the cursor, 1 fps change-gated + `leftMouseUp` interaction keyframes (~100 ms after click/drag-select) with clicked AX element + selected text breadcrumbs, plus grep-friendly `~/Library/Application Support/AgySense/screen/activity.log`. Automatically skips password managers, `AXSecureTextField` focus/clicks, and private/incognito browser windows, and suspends during sleep/lock.
- **Privacy Kill-Switch (`F5`)**: A subtle zero-CPU click-through cyan screen-edge glow shows while actively recording and hides completely when paused with `F5` (invertible from the menu bar via `Edge Glow When Paused (Invert)`).

## Starting Voice Focus in a Conversation

Use the current `Conversation ID` as `<conv_id>`:

1. Ensure `AgySense.app` is running (`pgrep -x AgySense` or `open ~/Applications/AgySense.app` / `open ~/Desktop/agy-sense/AgySense.app`).
2. Claim voice focus for this conversation:
   ```bash
   agy-ptt --init-session <conv_id>
   ```
3. Arm the background inbox watcher (`IsDaemon=false`, `WaitMsBeforeAsync=500`, omit `NotificationTimeoutSeconds`):
   ```bash
   agy-ptt --wait-next --session <conv_id>
   ```

## Handling a Voice Wakeup

`agy-ptt --wait-next` outputs each `.m4a` path on its own line, followed immediately by hot context (disable with `--paths-only`):
- `[activity]` lines from that clip's span (`[start_ts - 2 .. end_ts + 1]`, max 6 deduped lines, including app, window, clicked AX element, and selected text).
- `[frame]` path to 1 pre-extracted keyframe JPEG (last click inside the span, or midpoint).
- `[asr]` rough text preview (if local `sherpa-onnx` SenseVoice/Paraformer is installed and clip ≤ 45s).

1. If `--wait-next` outputs no file paths, voice focus moved elsewhere — do not re-arm.
2. Call `read_file` on every returned `.m4a` path in order. Whenever the `[activity]` or `[asr]` lines indicate the user is referencing something on screen ("look at this", "what I clicked", "how should I reply"), call `read_file` on both the `.m4a` AND the `[frame]` JPEG in a **single parallel turn** (zero extra round-trips).
3. Re-arm `agy-ptt --wait-next --session <conv_id>` immediately (unless asked to stop).
4. **Recover cutoffs, scan unread speech, or inspect system/meeting audio**:
   - Check daemon health (mic + system ring): `agy-ptt --status`
   - Clipped start/end: `agy-ptt --expand <clip_path> --before 5 --after 5`
   - Visual speech timeline: `agy-ptt --timeline --last 120 [--source mic|system|mix]`
   - Lazy on-demand ASR thumbnails (0 MB idle RAM): `agy-ptt --thumbnail --last 180 [--source mic|system|mix] [--asr sensevoice|paraformer|apple]`
   - Slice exact raw audio span (mic, system playback, or mixed call audio): `agy-ptt --slice --from <ts> --to <ts> [--source mic|system|mix]`

## Optional Offline ASR Thumbnails

Install the optional local `sherpa-onnx` thumbnail runtime into `~/.local/share/agy-sense/`:

```bash
./scripts/install-asr.sh sensevoice   # default (~186 MB total, includes BGM/Speech tags)
./scripts/install-asr.sh paraformer   # compact (~102 MB total)
```

Override the default backend via `--asr`, `AGY_ASR_BACKEND`, or `~/.config/agy-sense/config.json` (e.g. `{ "asr_backend": "sensevoice" }`).

## Inspecting Screen & Deictic References ("what is this?")

Prefer the cheapest layer that answers the question:

1. **Check daemon health & grep text activity first (~10 ms, ~50 tokens)** — find which Slack channel, PR, tab, clicked element, or highlighted snippet the user is looking at:
   ```bash
   agy-screen --status
   grep -i slack "$HOME/Library/Application Support/AgySense/screen/activity.log" | tail -n 10
   agy-screen --timeline --last 180
   ```
2. **Deep Accessibility DOM outline (no screenshot needed)**:
   ```bash
   agy-screen --ax
   ```
3. **Exact timestamp-aligned frame** — look up the audio clip's `start_ts`/`end_ts` in `~/Library/Application Support/AgySense/audio/inbox.jsonl`, then extract the exact 1440px JPEG from that second (even if the user already switched windows):
   ```bash
   agy-screen --frame --at <unix_ts>
   ```
4. **Multi-point deixis ("this one... and that one...")** — lazily mux the wall-clock-aligned screen frames + raw audio into one short `.mp4` and inspect via `read_file`:
   ```bash
   agy-screen --sync-video --audio <clip.m4a>
   ```
5. **Visual scan across minutes** — zero-ML contact sheet PNG (`4x2` for 3 min, or `6x5` 30-tile dense mosaic for 10 min):
   ```bash
   agy-screen --overview --cols 4 --rows 2 --last 180
   agy-screen --overview --cols 6 --rows 5 --last 600
   ```

## Building from Source (Developers)

```bash
./scripts/setup-signing-cert.sh   # optional: one-time local cert so macOS TCC permissions persist across rebuilds
./build.sh
open ./AgySense.app
```
