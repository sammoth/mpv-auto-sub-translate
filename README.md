# auto-sub-translate

> [!CAUTION]
> **Privacy:** In modes that include speech (the default), this script extracts the entire selected audio track (including local files) and uploads it to [OpenRouter](https://openrouter.ai) and its upstream model providers. On-screen text is read locally on macOS; no video frames are uploaded, only the recognized text is sent for translation. Don't use this on sensitive or private media, and check your OpenRouter retention settings first.

![The uosc menu showing subtitle modes and the steps a job will run before starting](screenshot.jpeg)

An mpv script that transcribes and translates whatever you're playing into styled `.ass` subtitles, using OpenRouter for transcription and translation. On macOS it can also read burned-in captions, titles, and signs directly from the video.

## How it works

1. Extracts the currently selected audio track with `ffmpeg` as mono Opus.
2. Transcribes it through OpenRouter (default: `microsoft/mai-transcribe-2.5`) with word-level timestamps and speaker labels.
3. Builds subtitle cues locally from those word timings, giving each speaker a distinct pastel color.
4. Sends the cues to an LLM (default: `google/gemini-helium`) in a single streamed request for most videos, or in batches for very long ones. It only returns `{id, text}` plus a small glossary for consistent names, so timing is never rewritten by the model.

The finished translation is loaded as the primary subtitle track, and the original-language transcript is added as a secondary track. A small overlay shows progress while it runs.

Everything is cached by file content, track, and target language, so replaying something you already processed is instant and free.

## Features

- **Speaker colors:** Diarization labels each speaker and assigns them a pastel color; lines without a speaker fall back to your `sub-color`.
- **On-screen text (macOS):** Uses Apple's Vision framework locally via a small Swift helper to read burned-in captions, titles, and signs before translating them.
- **Online video support:** Works with YouTube and other yt-dlp sites, reusing the track metadata mpv already fetched.
- **Matches your mpv style:** Reads your `sub-font`, `sub-font-size`, outline, shadow, margins, and border settings so the subtitles fit in with the rest of your config.
- **Interactive uosc menu:** Shows what's already cached for the current file and lets you preview what will be uploaded, translated, or replaced before spending money.
- **Optional auto mode:** Set `auto=yes` in the config to run automatically when a file loads (can skip short clips and files that already have subtitles in your target language).
- **Exportable:** Save cached subtitles next to a local video as `<video>.<lang>.ass`, or enable `save_next_to_file=yes`.

## Install

You'll need:
- mpv >= 0.38 (tested on 0.42)
- `ffmpeg` built with libopus
- `curl` (>= 8.3 recommended)
- An [OpenRouter](https://openrouter.ai) API key
- `yt-dlp` if you want to use it on YouTube and other online videos
- macOS with Xcode command line tools (`xcode-select --install`) for on-screen text

Link the script into your mpv config directory and optionally copy the example options file:

```sh
ln -s "$PWD/scripts/auto-sub-translate" ~/.config/mpv/scripts/auto-sub-translate
cp script-opts/auto_sub_translate.conf ~/.config/mpv/script-opts/   # optional
```

Set your API key via the `OPENROUTER_API_KEY` environment variable, or put it in a file and point `api_key_file=` at it (mpv paths like `~~/openrouter.key` work). On macOS, mpv launched from the Dock won't inherit your shell environment, so `api_key_file` is usually easier.

`ffmpeg`, `curl`, and `yt-dlp` are looked up on `PATH` unless you override `ffmpeg_path`, `curl_path`, or `ytdl_path`.

## Usage

No keybindings are set by default. Add whichever ones you want to `input.conf`:

```
ctrl+t       script-binding auto_sub_translate/generate
ctrl+T       script-binding auto_sub_translate/regenerate
ctrl+alt+t   script-binding auto_sub_translate/cancel
#            script-binding auto_sub_translate/toggle-progress
#            script-binding auto_sub_translate/menu
#            script-binding auto_sub_translate/generate-text
#            script-binding auto_sub_translate/generate-speech-signs
#            script-binding auto_sub_translate/generate-speech-text
alt+j        script-message-to auto_sub_translate generate ja   # one-off language
```

- **generate** loads cached subtitles if they exist. If only the transcript or OCR data is cached (for example, when switching target languages), it just runs translation. Otherwise it runs the full pipeline. Pressing it while a job is running brings the progress panel back up.
- **regenerate** cancels any active job for that file and re-runs its stages from scratch, replacing the cached result.
- **cancel** stops the current job. Anything that already finished stays cached.

To pick which spoken language gets transcribed, select that audio track before running.

There are also a few script messages you can bind or call directly:

```
script-message-to auto_sub_translate generate [lang] [mode]
script-message-to auto_sub_translate regenerate [lang] [mode]
script-message-to auto_sub_translate rebuild-ass [lang] [mode]
script-message-to auto_sub_translate save [lang] [overwrite] [mode]
```

Use `""` to keep the default target language, e.g. `generate "" text`. `rebuild-ass` re-renders cached subtitles after style changes without calling any API. `save` writes `<video>.<lang>.ass` next to a local file (it won't replace an existing different file unless you pass `overwrite`).

### uosc menu

If you use [uosc](https://github.com/tomasklaen/uosc), bind `script-binding auto_sub_translate/menu` or add a button to `controls=` in `uosc.conf`:

```
<has_audio>button:auto_sub_translate
```

Modes marked **free** load straight from cache. Modes marked **paid…** open a confirmation screen listing each step before anything starts.

## Modes and on-screen text (macOS)

Pick a default with `mode=` or pass one to a command:

- **speech** (default): Transcribe and translate the audio track.
- **text** (*Signs + captions* in the menu): Read and translate all on-screen text: signs, titles and burned-in captions. Audio isn't touched or uploaded.
- **speech+signs** (*Speech + signs*): Audio plus signs, skipping bottom-center captions that usually just repeat what's being said.
- **speech+text** (*Speech + signs + captions*): Speech plus all on-screen text, minus captions that only repeat what's being said. Speech is moved out of the way of captions and signs.

The Swift helper (`scripts/auto-sub-translate/helper/vision-ocr.swift`) compiles on first use. The very first run takes an extra minute or so while macOS prepares its recognition models; after that, an 11-minute 1080p video took around 50 seconds on an M4 Max.

Text that stays steady near the bottom center is treated as a caption, and its translation covers the original (or goes above it with `ocr_caption_position=above`). Other text is treated as a sign and its translation is placed next to it. Speech stays at the bottom unless a translated caption or sign is in the way; then it goes below that if there's room, and above it if not. Brief flashes, tiny text, and persistent logos are filtered out, and the translator skips noise, names, and text already in your target language.

In the modes with speech, the translator marks on-screen text that just writes out what's being said, and those lines are left out, so only captions that add something (comments, jokes, explanations) are shown. They're still translated and saved: `text` mode shows them all, and `ocr_hide_repeats=no` brings them back without another API call. Translations saved before this feature have no marks; use **regenerate** to get them.

Because captions in unusual positions (like the top of the frame) are classified as signs, `speech+signs` will translate those too (unless they repeat the speech).

### Caching and reuse

Transcripts and OCR output are cached separately, so audio is uploaded once and video text is read once regardless of which modes you switch between.

Only one combined translation is kept per file, audio track, and target language:
- If it already covers what you ask for (e.g. running `speech` after `speech+text`), those lines are pulled out for free.
- Otherwise, existing saved text and the new text are translated together so the model has full context, and that replaces the stored translation.

If a job fails or gets canceled, the previous translation stays intact.

## Online videos

For streams mpv opens via `yt-dlp`:
- Reuses mpv's existing yt-dlp metadata (`--load-info-json`), retrying once with a fresh lookup if the stream URLs have expired.
- Downloads the exact audio format ID you currently have selected (so picking a dubbed track transcribes that language).
- Passes through mpv's `ytdl-raw-options` (cookies, proxies, etc.).
- Caches by video ID, so different URLs for the same video share one entry.
- Downloads the video (up to 1080p) when using an on-screen text mode.
- Live streams aren't supported.

Direct links to plain video files are read straight by `ffmpeg`.

## Style and cache

Subtitle styling mirrors mpv's `sub-*` options automatically, and cached `.ass` files are re-rendered on load whenever those options change. Use `ass_font`, `ass_font_size`, `ass_outline`, or `ass_bold` if you want separate overrides, or tweak `speaker_colors`, `pastel_lightness`, `pastel_saturation`, and `hue_offset`.

See `script-opts/auto_sub_translate.conf` for all available options, including model choices, reasoning effort, OCR tuning (`ocr_langs`, `ocr_fps`, `ocr_size`, `ocr_processes`), `keyterms`, and progress panel layout.

Cache lives in `~~cache/auto-sub-translate/` (`~/Library/Caches/io.mpv` on macOS, `~/.cache/mpv` on Linux). Local files are hashed by file size plus their first and last 64 KiB, so renaming or moving a file keeps its cache.

## Limitations

- If the detected spoken language already matches `target_lang`, no translation runs and the transcript is loaded directly. Because transcription reports one language per file, brief foreign-language scenes won't be translated.
- `.ass` subtitles scale with video height instead of window height. On letterboxed fullscreen playback (like 2.39:1 on a 16:9 display), they'll look smaller than mpv's built-in text subtitles.
- `sub-ass-override=force` overrides our styles and drops the per-speaker colors.
- Very long audio tracks (~1 h 40 m+ at the default 32 kbps) are split into upload chunks, and speaker numbering resets at each chunk boundary, so colors can shift there.

## Tests

The pure Lua modules have unit tests that run inside mpv against fixtures in `test/fixtures/`:

```sh
TEST_ROOT=$PWD mpv --no-config --idle=once --vo=null --ao=null --msg-level=all=no,run=info --script=test/run.lua
```

`test/fake_job.lua` lets you preview the progress panel without calling any API, and `test/e2e.lua` runs real command sequences (see its header for usage).
