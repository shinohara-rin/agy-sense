# agy-sense

Always-on audio and screen memory for [Antigravity (`agy`)](https://antigravity.google) on macOS.

## Why this exists

Working with a coding agent still breaks your flow whenever you have to stop, type out what you are looking at, take a screenshot, or explain which tab and line you mean.

With `agy-sense` running in your menu bar, you just talk and point. Tap `Right ⌘` after you finish a thought (or hold it for push-to-talk) and say "look at what I just highlighted" or "how should I reply to this message." Even if you already switched windows, Antigravity can pull the raw audio clip and the exact screen frame from that second.

Most screen-memory tools run always-on OCR, local transcription, and vector databases in the background, burning CPU and gigabytes of RAM while discarding tone of voice, layout, and small visual details. Following the Bitter Lesson, `agy-sense` keeps two small rolling ring buffers on the same Unix clock (~25 to 50 MB RAM total) and lets Antigravity's native multimodal models read raw audio, hardware-encoded video frames, or the Accessibility tree only when you ask.

## Install with Antigravity

Requires Apple Silicon macOS 14+ and [Antigravity](https://antigravity.google). Paste this prompt into an Antigravity session:

```text
Install and set up https://github.com/shinohara-rin/agy-sense on this Mac:
1. Download the latest AgySense-*-macos-arm64.zip from GitHub Releases, unzip AgySense.app into ~/Applications/AgySense.app, clear macOS quarantine (`xattr -dr com.apple.quarantine ~/Applications/AgySense.app`), and symlink `agy-ptt` and `agy-screen` from `~/Applications/AgySense.app/Contents/MacOS/` into `~/.local/bin/`.
2. Download `skills/agy-sense/SKILL.md` from the repo into `~/.gemini/skills/agy-sense/SKILL.md`.
3. Run `open ~/Applications/AgySense.app` and walk me through granting Microphone, Screen Recording, and Accessibility permissions from the menu-bar icon.
4. (Optional) If I want offline audio search thumbnails, download and run `scripts/install-asr.sh sensevoice` from the repo.
```

Once installed, ask Antigravity to turn on voice mode, check what was on your screen, or explain what it can do. All CLI commands and agent workflows live in [skills/agy-sense/SKILL.md](skills/agy-sense/SKILL.md).

## What runs on your Mac

`AgySense.app` lives in the macOS menu bar with no Dock icon and no windows. It owns one set of macOS permissions and supervises two lightweight buffers:

- Audio ring (`agy-ptt`, ~10 MB RAM): keeps the last 10 minutes of 16 kHz mono microphone audio (~19 MB on disk). Tap `Right ⌘` (or any custom hotkey set from the menu bar) as a voice enter key to send what you just said, or hold it for push-to-talk. If the start or end gets clipped, Antigravity can expand the slice directly from the ring buffer.
- Optional warm background ASR (`agy-ptt --asr-daemon`, when local `sherpa-onnx` is installed): keeps the local SenseVoice/Paraformer model warm in memory, runs VAD + speaker-bleed-gated decoding only on active speech into a rolling `transcripts.jsonl` with window/overlay context tags (`context_rules` in `~/.config/agy-sense/config.json`), and supplies near-instant `[asr]` previews for `--wait-next` (including filtered recent unmarked speech) and `--timeline`. Toggleable independently from the menu bar.
- System audio ring (via ScreenCaptureKit, no virtual audio driver needed): keeps a rolling 10-minute buffer of system playback alongside the mic ring so Antigravity can also hear meetings, videos, or both tracks together. Toggleable independently from the menu bar.
- Screen and Accessibility ring (`agy-screen`, ~12 MB RAM): records 1 fps change-gated frames plus click and selection keyframes from your active display as 60-second hardware HEVC `.mp4` chunks (capped at 3 hours or 500 MB), alongside a plain-text `activity.log` of active apps, window titles, clicked elements, and selected text.
- Optional UI-anchored floating side chat (`agy-sticker`): standalone Accessibility daemon spawned on demand (`agy-sticker open`) that pins ephemeral Stickies-style side chats directly to a highlighted paragraph, window, or browser tab.

## Privacy

A subtle click-through cyan border glow appears while recording is active so you always know when capture is on. Press `F5` anytime to pause or resume both microphone and screen capture, hiding the border glow completely while paused. If you prefer the reverse, flip `Edge Glow When Paused (Invert)` in the menu bar.

Password managers (1Password, Apple Passwords, Keychain Access, Bitwarden, KeePassXC, Dashlane, LastPass), macOS security prompts, password fields, and private or incognito browser windows are skipped automatically. Capture also suspends automatically when your Mac sleeps or locks.

Ring buffers stay under `~/Library/Application Support/AgySense` (excluded from Time Machine and iCloud backups) and roll over automatically. Nothing is sent anywhere unless you ask Antigravity to read a clip or frame in a conversation.
