---
name: agy-sense
description: Zero-gap macOS audio + hardware HEVC screen + Accessibility ring buffers for Antigravity. Use whenever voice mode is active, when an agy-ptt --wait-next wakeup delivers an audio clip, or when the user asks about what is/was on their screen ("look at this", "what did I just highlight", "how should I reply to that message").
---

# agy-sense (Audio + Screen + AX Ring Buffers)

`AgySense.app` runs in the macOS menu bar (`LSUIElement`, ~25-50 MB RAM total) and maintains two rolling ring buffers aligned on the same Unix epoch clock:

- **Audio Ring (`agy-ptt`)**: 10-min 16 kHz mono PCM (`~/Desktop/agy-ptt/ring/`, ~19 MB). Tap `Right ⌘` (`<0.4s`) as Voice Enter or hold (`≥0.4s`) for Push-to-Talk.
- **Screen + AX Ring (`agy-screen`)**: 3-hour / 500 MB cap hardware HEVC fragmented `.mp4` chunks (`~/Desktop/agy-screen/ring/`), 1 fps change-gated + `leftMouseUp` interaction keyframes (~100 ms after click/drag-select), plus grep-friendly `~/Desktop/agy-screen/activity.log`.
- **Privacy Kill-Switch (`F5`)**: Press `F5` anytime to pause/resume **both** mic and screen with a zero-CPU click-through cyan screen-edge glow (invertible from the menu bar).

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

1. If `--wait-next` outputs no file paths, voice focus moved elsewhere — do not re-arm.
2. Call `read_file` on every returned `.m4a` path in order to listen directly to the raw audio.
3. Re-arm `agy-ptt --wait-next --session <conv_id>` immediately (unless asked to stop).
4. **Recover cutoffs or scan unread speech**:
   - Check daemon health: `agy-ptt --status`
   - Clipped start/end: `agy-ptt --expand <clip_path> --before 5 --after 5`
   - Visual speech timeline: `agy-ptt --timeline --last 120`
   - Lazy on-demand ASR thumbnails (0 MB idle RAM): `agy-ptt --thumbnail --last 180` (optional `--asr sensevoice|paraformer|apple`, `--asr-locale <locale>`)
   - Slice exact raw audio span: `agy-ptt --slice --from <ts> --to <ts>`

## Optional Offline ASR Thumbnails

Install the optional local `sherpa-onnx` thumbnail runtime into `~/.local/share/agy-sense/`:

```bash
./scripts/install-asr.sh sensevoice   # default (~186 MB total, includes BGM/Speech tags)
./scripts/install-asr.sh paraformer   # compact (~102 MB total)
```

Override the default backend via `--asr`, `AGY_ASR_BACKEND`, or `~/.config/agy-sense/config.json` (e.g. `{ "asr_backend": "sensevoice" }`).

## Inspecting Screen & Deictic References ("what is this?")

Prefer the cheapest layer that answers the question:

1. **Check daemon health & grep text activity first (~10 ms, ~50 tokens)** — find which Slack channel, PR, tab, or thread the user is looking at:
   ```bash
   agy-screen --status
   grep -i slack ~/Desktop/agy-screen/activity.log | tail -n 10
   agy-screen --timeline --last 180
   ```
2. **Deep Accessibility DOM outline (no screenshot needed)**:
   ```bash
   agy-screen --ax
   ```
3. **Exact timestamp-aligned frame** — look up the audio clip's `start_ts`/`end_ts` in `~/Desktop/agy-ptt/inbox.jsonl`, then extract the exact 1440px JPEG from that second (even if the user already switched windows):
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
