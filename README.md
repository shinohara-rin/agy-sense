# agy-sense

Ultra-lightweight, zero-dependency macOS sensory ring buffers (audio + screen + Accessibility) for native multimodal AI agents.

Built around the **Bitter Lesson** for multimodal harnesses: instead of heavy OCR/Whisper/RAG glue that throws away raw signal, keep two tiny (~10–12 MB RAM each) rolling ring buffers aligned on the same Unix clock and let strong native multimodal models pull exact slices on demand.

## Components

| Component | Artifact | Footprint | What it does |
|---|---|---|---|
| `app/` | `AgySense.app` | Menu-bar only (`LSUIElement`) | Headless singleton supervisor that owns one global `agy-ptt` + `agy-screen` daemon inside a single macOS `.app` bundle for clean one-time TCC permissions across all sessions. |
| `audio/` | `agy-ptt` | ~10 MB RAM, <0.5% CPU | Continuous 10-min 16kHz mono PCM ring buffer (~19 MB on disk). Tap `Right ⌘` (`<0.4s`) as Voice Enter or hold (`≥0.4s`) for PTT; random-access `--timeline`, `--thumbnail`, `--slice`, `--expand`. |
| `screen/` | `agy-screen` | ~12 MB RAM, ~0% CPU | Change-gated `ScreenCaptureKit` + `AXUIElement` ring buffer encoded as **60s hardware HEVC (`.mp4`) fragmented chunks** (3h / 500 MB cap). Press `F5` for mic+screen privacy pause with zero-CPU cyan edge glow. Grep-friendly `activity.log`, deep-DOM `--ax`, adaptive `--overview` mosaic, hardware `--frame --at <ts>`, and lazy `--sync-video`. |

## Quick Start

```bash
./build.sh
open ./AgySense.app
```

`AgySense.app` appears only in the macOS menu bar (no Dock icon, no windows) and supervises both ring buffers globally. Every terminal or AI agent session simply calls the stateless CLI commands (`agy-ptt` / `agy-screen`).

### Audio primitives (`agy-ptt`)

```bash
agy-ptt --status
agy-ptt --timeline --last 120
agy-ptt --thumbnail --last 180                       # lazy on-demand ASR thumbnails (0 MB idle RAM)
agy-ptt --thumbnail --asr sensevoice|paraformer|apple
agy-ptt --slice --from <ts> --to <ts>
agy-ptt --expand <clip.m4a> --before 5 --after 5
```

Install the optional local ASR thumbnail runtime (`SenseVoice int8` default, or `paraformer`):

```bash
./scripts/install-asr.sh sensevoice   # default (~186 MB total, includes BGM/Speech tags)
./scripts/install-asr.sh paraformer   # ultra-compact (~102 MB total)
```

Configure the default backend via `--asr`, `AGY_ASR_BACKEND`, or `~/.config/agy-sense/config.json`:

```json
{ "asr_backend": "sensevoice", "asr_locale": "zh-CN" }
```

### Screen + AX primitives (`agy-screen`)

```bash
agy-screen --status
agy-screen --timeline --last 180
agy-screen --ax
agy-screen --overview --cols 4 --rows 2 --last 180   # 8-tile overview
agy-screen --overview --cols 6 --rows 5 --last 600   # 30-tile 10-min mosaic
agy-screen --frame --at <unix_ts>                    # exact 1440px JPEG
agy-screen --sync-video --audio <clip.m4a>           # lazy aligned A/V .mp4
```

Grep recent window/app/focus activity directly:

```bash
grep -i slack ~/Desktop/agy-screen/activity.log | tail -n 10
```

## Privacy

- Press **`F5`** (`Fn+F5` or MacBook physical `F5`) anytime to pause/resume screen capture with a click-through cyan screen-edge glow indicator.
- All runtime data (`ring/`, `clips/`, `views/`, `*.jsonl`, `activity.log`) stays strictly local and is excluded by `.gitignore`.

## Roadmap

- **`AgySense.app` (Menu-Bar Singleton Daemon)**: Package both audio + screen/AX ring buffers into a single `LSUIElement` macOS menu-bar app (status bar icon only, no GUI) with one-time macOS TCC permissions, leaving all CLIs (`agy-ptt`, `agy-screen`, `agy-sense`) as pure stateless clients across all agent sessions.
- **Forgetting-Curve Compaction (Temporal + Spatial Mipmap)**: Record recent working memory (last 5–10m) at high FPS + full resolution + every click/selection keyframe, then progressively thin low-salience frames and downscale resolution (`1440px → 960px → 480px`) as history ages from minutes to hours/days.
- **Voice-Triggered Cue (No-Hotkey Mode)**: Pair the VAD gate with a lightweight single-token native audio decision model (e.g., `PolyAI/Dialog-DCN-1-E4B` 4-bit or `Qwen-Audio-Jev-0.8B`) to detect *"addressed to AI + end-of-turn"* directly from prosody, keeping physical `Right ⌘` as deterministic fallback.
- **Incremental Thumbnail Cache**: Cache per-episode ASR thumbnails so repeated `--thumbnail` queries return in `<0.1s`.
- **Unified Agent Skill**: Ship a single `agy-sense` skill exposing audio, screen, `activity.log` grep, and `--sync-video` to any conversation.

