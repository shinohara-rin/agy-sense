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

1. Ensure `AgySense.app` is running (`pgrep -x AgySense` or `open ~/Applications/AgySense.app`).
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
- `[asr]` rough text preview for any clip length (near-instant when the warm resident `sherpa-onnx` ASR daemon is running).
- `[unmarked-asr]` optional lines for recent uncommitted speech segments in the mic ring shortly before the clip (default max silence gap `45s`, lookback `90s`, annotated with `[app:...]` and any matched `[context:...]` rules, with exact `[start..end]` timestamps so you can decide at a glance whether to `--slice` or `--expand` earlier spoken context).

1. If `--wait-next` outputs no file paths, voice focus moved elsewhere — do not re-arm.
2. Call `read_file` on every returned `.m4a` path in order. Whenever the `[activity]` or `[asr]` lines indicate the user is referencing something on screen ("look at this", "what I clicked", "how should I reply"), call `read_file` on both the `.m4a` AND the `[frame]` JPEG in a **single parallel turn** (zero extra round-trips). If `[unmarked-asr]` shows relevant earlier thoughts the user spoke before pausing and tapping the hotkey, use `agy-ptt --slice --from <ts> --to <ts>` or `--expand` to listen to the raw audio.
3. Re-arm `agy-ptt --wait-next --session <conv_id>` immediately (unless asked to stop).
4. **Recover cutoffs, scan unread speech, or inspect system/meeting audio**:
   - Check daemon health (mic + system ring + warm ASR + context rules): `agy-ptt --status`
   - Inspect live frontmost app, active floating overlays, and matching `context_rules`: `agy-ptt --context`
   - Clipped start/end: `agy-ptt --expand <clip_path> --before 5 --after 5`
   - Visual speech timeline (automatically annotated with `[app:...]`, `[context:...]`, and `[asr]` from rolling `transcripts.jsonl`): `agy-ptt --timeline --last 120 [--source mic|system|mix]`
   - ASR thumbnails (reuses warm resident daemon when running, or runs lazy batch): `agy-ptt --thumbnail --last 180 [--source mic|system|mix] [--asr sensevoice|paraformer|apple]`
   - Slice exact raw audio span (mic, system playback, or mixed call audio): `agy-ptt --slice --from <ts> --to <ts> [--source mic|system|mix]`

## Optional Warm Resident Background ASR & Context Rules

Install the optional local `sherpa-onnx` runtime into `~/.local/share/agy-sense/`:

```bash
./scripts/install-asr.sh sensevoice   # default (~186 MB total, includes BGM/Speech tags)
./scripts/install-asr.sh paraformer   # compact (~102 MB total)
```

Once installed, `AgySense.app` automatically supervises a low-CPU warm resident worker (`agy-ptt --asr-daemon`, toggleable from the menu bar via `Background Warm ASR`). It keeps the model loaded in memory, runs VAD + speaker-bleed-gated offline decoding only on active mic speech segments into a rolling `transcripts.jsonl` (capturing frontmost app/window and visible floating overlay windows during speech), and serves instant tail flushes over a per-user UNIX socket so `--wait-next`, `--timeline`, and `--thumbnail` never pay cold-start latency.

Configure backends, `[unmarked-asr]` lookback windows, or custom window/overlay tagging and filtering rules in `~/.config/agy-sense/config.json` (hot-reloaded automatically on save; use `agy-ptt --context` to inspect live app/overlay names and bundle IDs):

```json
{
  "asr_backend": "sensevoice",
  "unmarked_max_gap_seconds": 45,
  "unmarked_lookback_seconds": 90,
  "default_context_rules": true,
  "context_rules": [
    {
      "tag": "dictation",
      "match": { "scope": "overlay", "app": ["Spokenly", "Superwhisper", "Wispr Flow"] },
      "unmarked": "suppress"
    },
    {
      "tag": "meeting",
      "match": { "scope": "any", "window": ["Google Meet", "Zoom Meeting", "Huddle"] },
      "unmarked": "tag"
    }
  ]
}
```

- `scope`: `"any"` (frontmost + visible floating overlays), `"overlay"` (non-frontmost floating HUDs only), or `"frontmost"`.
- `unmarked`: `"tag"` (emit `[unmarked-asr]` with `[context:<tag>]`), `"fold"` (emit a compact metadata-only line without text), `"suppress"` (omit from `--wait-next` while keeping tagged in `--timeline`), or `"drop"` (skip transcribing altogether).
- Built-in defaults (`default_context_rules: true`) suppress floating dictation HUD overlays (`dictation`) from `[unmarked-asr]` and tag calls/meetings (`meeting`); user rules run first and override defaults cleanly.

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

## Floating Sticker (`agy-sticker`)

When the user asks a quick, ephemeral side-question while reading or browsing (e.g., "what is error code 118?"), any agent can spawn a lightweight floating Stickies-style chat window anchored to the target UI component or tab (even if the user already switched away), backed by a local Claude Code session without cluttering the main conversation:

```bash
agy-sticker open \
  --prompt "Explain what error code 118 means in this codebase and where it is handled" \
  --at 1797001050 \
  --target-text "error code 118" \
  --context "App: Editor | Selected: error code 118" \
  --image "/path/to/frame.jpg" \
  --title "Error code 118"
```

- **Smart deferred target binding**: `agy-sticker --daemon` keeps an in-memory rolling ring of recent AX selections and tabs (`agy-sticker history --last 120`). Pass `--at <clip_start_ts>` and/or `--target-text "<highlighted_phrase>"` / `--target-url <url>` / `--target-window <title>` / `--target-app <app>` so that if the user highlighted text on Tab A, spoke, and immediately switched to Tab B before `agy-sticker open` ran, the sticker binds silently to Tab A (using Tab A's harvested `<sticker_context>`), streams in the background without flashing on Tab B, and pops onto that paragraph as soon as the user returns to Tab A.
- **Right-edge presence pill & cross-tab pop-out**: Whenever one or more stickers are hidden (off-tab, background app, or scrolled out), a compact floating pill appears flush against the right screen edge (pulsing while streaming; showing a count only when 2+ chats are hidden). Clicking the pill — or running `agy-sticker summon [--id <id>]` — temporarily detaches the anchor and pops the sticker onto the global floating top layer.
- **Non-blocking**: returns JSON immediately (`{"ok":true,"id":"...","anchored":true,"visible":true,"app":"..."}`) so the caller can continue or re-arm `agy-ptt --wait-next` right away.
- **Follow-up & stop**: `agy-sticker send --prompt "..." [--id <id>]` sends a follow-up (or interrupts & steers mid-generation); `agy-sticker stop [--id <id>]` stops an active turn.
- **Automatic UI context & skill**: on spawn, `agy-sticker` automatically harvests Accessibility context from the anchored window/UI component (skipping password managers and private windows) and loads `skills/agy-sticker/SKILL.md` into the sticker's Claude session.
- **Window management**: finished unpinned stickers are replaced on next `open` (actively streaming background stickers and pinned stickers are preserved unless `--new` is passed); drag to reposition relative offset while staying anchored; click Pin to detach into free-floating mode or drag Pin onto any UI component to re-bind; `Esc` stops streaming or closes when idle.
- **Standalone daemon**: `agy-sticker` runs as its own independent single-binary daemon (`sticker/bin/agy-sticker --daemon`, auto-started by `agy-sticker open`), decoupled from `AgySense.app` and needing only Accessibility permission. Rebuild independently with `./sticker/build.sh`; manage via `agy-sticker restart`, `agy-sticker quit`, `agy-sticker history [--last 120]`, `agy-sticker list`, `agy-sticker summon [--id <id>]`, and `agy-sticker close [--id <id> | --all]`.

## Building from Source (Developers)

```bash
./scripts/setup-signing-cert.sh   # optional: one-time local cert so macOS TCC permissions persist across rebuilds
./build.sh
open ./AgySense.app
```
