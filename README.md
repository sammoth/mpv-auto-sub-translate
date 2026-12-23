# auto-sub-translate (mpv)

> [!CAUTION]
> **Privacy warning:** When triggered in a mode that includes speech (the default), this script extracts and **uploads the entire selected audio track of whatever you are playing** (including local files) to **[OpenRouter](https://openrouter.ai)** and its upstream transcription/translation model providers. On-screen text is read on your Mac: no pictures are uploaded, but the recognized text is, for translation. Do not use it on private, confidential, or sensitive media, and check your OpenRouter privacy and data-retention settings before use.

Generates subtitles for whatever mpv is playing:

1. extracts the selected audio track with ffmpeg (mono Opus),
2. transcribes it with **MAI-Transcribe 2.5** via OpenRouter, using word timestamps and speaker labels,
3. builds subtitle cues locally from the word timings, as an `.ass` file with a **pastel colour per speaker**,
4. translates the whole transcript in one streamed, schema-constrained LLM request (default **Gemini 4 Hydrogen**). The model only sees and returns `{id, text}`, so it can't touch the timing.

On macOS it can also translate text in the picture; see [On-screen text](#on-screen-text-macos).

Results are cached per file, audio track and target language, so loading them again is instant and free. A compact panel shows live progress while a job runs.

## Install

Requirements: mpv ≥ 0.38 (tested on 0.42), `ffmpeg` with libopus, `curl` (≥ 8.3 preferred), and an [OpenRouter](https://openrouter.ai) API key. For YouTube and other online videos, `yt-dlp` too (the same one mpv uses to play them). For on-screen text, macOS with Apple's command line tools (`xcode-select --install`).

`ffmpeg`, `curl` and `yt-dlp` are run from mpv's `PATH`. To use a specific binary instead, set `ffmpeg_path`, `curl_path` or `ytdl_path` in the script options.

```sh
ln -s "$PWD/scripts/auto-sub-translate" ~/.config/mpv/scripts/auto-sub-translate
cp script-opts/auto_sub_translate.conf ~/.config/mpv/script-opts/   # optional
```

Provide the key either as `OPENROUTER_API_KEY` in mpv's environment, or in a file referenced by `api_key_file=` (e.g. `~~/openrouter.key`). On macOS, mpv started from the Dock doesn't see your shell environment, so a key file is the reliable option there.

## Commands

Nothing is bound by default. Add to `input.conf`:

```
ctrl+t       script-binding auto_sub_translate/generate
ctrl+T       script-binding auto_sub_translate/regenerate
ctrl+alt+t   script-binding auto_sub_translate/cancel
#            script-binding auto_sub_translate/toggle-progress
#            script-binding auto_sub_translate/generate-text
#            script-binding auto_sub_translate/generate-speech-signs
#            script-binding auto_sub_translate/generate-speech-text
alt+j        script-message-to auto_sub_translate generate ja   # one-off target language
```

- **generate**: loads cached subtitles for this file + audio track + target language, if present. If only the transcript is cached (e.g. a new target language), it runs just the translation. Otherwise it runs the full pipeline. Pressing it again while a job runs re-shows the panel.
- **regenerate**: cancels any running job and re-runs everything from scratch, overwriting the cache for that target. Our previously added tracks are replaced, not duplicated.
- **cancel**: stops the running job. Stages that already finished stay cached; nothing partial is written.
- `script-message-to auto_sub_translate save [lang] [overwrite]`: saves the cached subtitles next to a local video as `<video>.<lang>.ass`. A different file with that name is only replaced with `overwrite`.
- `script-message-to auto_sub_translate rebuild-ass [lang]`: re-renders cached subtitles with the current style options, without any API calls.

The translation is added and selected as the primary subtitle. The original-language transcript is added too, but not selected.

Choose the language you want transcribed by selecting that audio track before generating.

`generate`, `regenerate` and `rebuild-ass` take a mode after the language, and `save` takes it last: `generate en text`, `save en overwrite text`. Use `""` for a default language: `generate "" text`.

## On-screen text (macOS)

The mode decides what gets translated. Set the default with `mode=`, or pass it to a command:

- **speech** (default): the audio track.
- **text**: all text in the picture: burned-in captions, titles and signs. The audio isn't used or uploaded.
- **speech+signs**: the audio track plus signs. Burned-in captions are left out, for videos where they repeat the speech.
- **speech+text**: everything: speech, captions and signs. Speech moves above a caption shown at the same time.

Text is read by Apple's Vision framework through a small Swift helper (`helper/vision-ocr.swift`), built on first use. The first run also takes about a minute longer while macOS prepares its recognition models. After that, an 11-minute 1080p video took about 50 seconds on an M4 Max.

Steady text centred near the bottom counts as a caption. Its translation goes above it, or over it with `ocr_caption_position=cover`. Anything else is a sign, translated next to the original. Text that is brief, tiny or on screen for much of the video (logos) is ignored, and the translator leaves out names, noise and text already in the target language.

Captions in other places (e.g. at the top) are treated as signs, so in `speech+signs` mode they're translated too.

### What gets reused

The transcript and the on-screen text are cached separately, so audio is uploaded once and the video is read once, whichever modes you use.

One translation is kept per file, audio track and target language. Everything in it is translated together, to give the model the most context:

- If it already contains what a mode needs, those lines are extracted from it, for free. E.g. `speech` after `speech+text`.
- Otherwise, what's saved and what's requested are translated together, and the result replaces it. E.g. `speech` after `text` translates speech, captions and signs, but shows only the speech.

`regenerate` redoes the transcript and/or on-screen text of its mode, then translates everything that was saved again. If a job fails or is cancelled, what was saved before is kept.

## uosc menu

With [uosc](https://github.com/tomasklaen/uosc) installed, `script-binding auto_sub_translate/menu` opens a menu for the default `target_lang`. It says what is saved for this file and lists the modes. Modes marked "free" load right away. Modes marked "paid…" open a list of what will be uploaded, translated and replaced, and only begin when you choose Start. For a control bar button that opens it (highlighted while a job runs), add this to `controls=` in `uosc.conf`:

```
<has_audio>button:auto_sub_translate
```

## YouTube and other online videos

For videos mpv plays through yt-dlp, the audio is fetched with yt-dlp, which adds a "download" row to the progress panel:

- The script uses the yt-dlp info mpv already looked up (`--load-info-json`), so the video isn't looked up again. If its stream links have expired (after a few hours, e.g. a long-paused video), it retries once with a fresh lookup.
- It downloads the format of the audio track you have selected. The format id is the number at the start of the track title, e.g. "251 - audio only", so selecting a dubbed track transcribes that language.
- mpv's `ytdl-raw-options` (cookies, proxy, …) are passed to yt-dlp as well.
- The cache is keyed by the video's id, so different links to the same video (`youtu.be/…`, `watch?v=…&t=90`, playlist entries) share one cache entry.
- On-screen text needs the video too, so it is downloaded as well (up to 1080p).
- Live streams aren't supported.

Plain media URLs (a direct link to a video file) are read by ffmpeg directly.

## Style

The subtitles use your mpv text-subtitle settings: `sub-font`, `sub-font-size`, `sub-bold`/`sub-italic`, `sub-outline-size`/`sub-outline-color`, `sub-shadow-offset`, `sub-back-color`, `sub-border-style`, `sub-spacing`, `sub-blur` and `sub-margin-y`. Each speaker gets a pastel text colour; lines without a speaker use `sub-color`. Long lines are wrapped by libass, the same way mpv wraps its own text subtitles.

The `ass_*` options override individual settings. If the style changes, cached subtitles are re-rendered automatically the next time they're loaded, with no API calls.

One difference: an `.ass` subtitle scales with the video's height, while mpv's text subtitles scale with the window's. They look identical when the window fits the video, but in fullscreen with letterboxing (e.g. a 2.39:1 film on a 16:9 screen), ours are proportionally smaller.

## Cache

`~~cache/auto-sub-translate/` (mpv's cache dir: `~/Library/Caches/io.mpv` on macOS, `~/.cache/mpv` on Linux):

```
<key>/meta.json
<key>/speech-*/transcript.json     raw word-level transcript
<key>/ocr-*/ocr.jsonl              raw on-screen text
<key>/translation-*/<lang>.json    the translation (what it contains, texts, glossary, cost)
<key>/*/source.ass, tr.<lang>.ass  subtitle files per mode, rebuilt from the above when loaded
bin/                               the compiled text recognition helper
```

- `<key>` for a local file is a hash of its size plus its first and last 64 KiB, so renaming or moving the file keeps its cache.
- For a yt-dlp video, `<key>` is `yt-<site>-<video id>`. Other URLs are keyed by the URL.
- `speech-*` identifies the audio track: `speech-a<track>-<lang>` for files, `speech-yt-<lang>` for yt-dlp videos. `ocr-*` identifies the video track the same way.

## Notes and limitations

- If the detected spoken language equals the target, there's no translation; the transcript is used as is. MAI reports one language per file, so occasional foreign-language scenes in, say, an English film aren't translated.
- `sub-ass-override=force` replaces our styles with your sub-* settings, which loses the speaker colours (the rest of the style already matches).
- Speaker numbers restart at the start of each upload chunk (only films over ~1 h 40 m at 32 kbps are split), so a speaker's colour can change at a chunk boundary.

## Development

Pure modules (`modes`, `menu`, `segment`, `ass`, `translate`, `sse`, `hash`, `langcodes`, `textutil`, `ocrcues`, and the helpers in `ytdl`) have tests that run inside mpv against real MAI, yt-dlp and text recognition output in `test/fixtures/`:

```sh
TEST_ROOT=$PWD mpv --no-config --idle=once --vo=null --ao=null --msg-level=all=no,run=info --script=test/run.lua
```

- `test/fake_job.lua` drives the progress panel with a simulated job (no API calls).
- `test/e2e.lua` runs real command sequences, e.g. `E2E_ACTIONS=generate,regenerate,generate:de` (see the file header).

`PLAN.md` has the design and the API probe results behind the choices.
