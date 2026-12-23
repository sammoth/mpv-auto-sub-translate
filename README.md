# auto-sub-translate (mpv)

> [!CAUTION]
> **Privacy warning:** When triggered, this script extracts and **uploads the entire selected audio track of whatever you are playing** (including local files) to **[OpenRouter](https://openrouter.ai)** and its upstream transcription/translation model providers. Do not use it on private, confidential, or sensitive media, and check your OpenRouter privacy and data-retention settings before use.

Generates subtitles for whatever mpv is playing:

1. extracts the selected audio track with ffmpeg (mono Opus),
2. transcribes it with **MAI-Transcribe 2.5** via OpenRouter, using word timestamps and speaker labels,
3. builds subtitle cues locally from the word timings, as an `.ass` file with a **pastel colour per speaker**,
4. translates the whole transcript in one streamed, schema-constrained LLM request (default **Gemini 4 Hydrogen**). The model only sees and returns `{id, text}`, so it can't touch the timing.

Results are cached per file, audio track and target language, so loading them again is instant and free. A compact panel shows live progress while a job runs.

## Install

Requirements: mpv ≥ 0.38 (tested on 0.42), `ffmpeg` with libopus, `curl` (≥ 8.3 preferred), and an [OpenRouter](https://openrouter.ai) API key. For YouTube and other online videos, `yt-dlp` too (the same one mpv uses to play them).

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
alt+j        script-message-to auto_sub_translate generate ja   # one-off target language
```

- **generate**: loads cached subtitles for this file + audio track + target language, if present. If only the transcript is cached (e.g. a new target language), it runs just the translation. Otherwise it runs the full pipeline. Pressing it again while a job runs re-shows the panel.
- **regenerate**: cancels any running job and re-runs everything from scratch, overwriting the cache for that target. Our previously added tracks are replaced, not duplicated.
- **cancel**: stops the running job. Stages that already finished stay cached; nothing partial is written.
- `script-message-to auto_sub_translate save [lang] [overwrite]`: saves the cached subtitles next to a local video as `<video>.<lang>.ass`. A different file with that name is only replaced with `overwrite`.
- `script-message-to auto_sub_translate rebuild-ass [lang]`: re-renders cached subtitles with the current style options, without any API calls.

The translation is added and selected as the primary subtitle. The original-language transcript is added too, but not selected.

Choose the language you want transcribed by selecting that audio track before generating.

## uosc menu

With [uosc](https://github.com/tomasklaen/uosc) installed, `script-binding auto_sub_translate/menu` opens a menu with all of the above for the default `target_lang`. Its first line says whether subtitles have already been generated for this file. For a control bar button that opens it (highlighted while a job runs), add this to `controls=` in `uosc.conf`:

```
<has_audio>button:auto_sub_translate
```

## YouTube and other online videos

For videos mpv plays through yt-dlp, the audio is fetched with yt-dlp, which adds a "download" row to the progress panel:

- The script uses the yt-dlp info mpv already looked up (`--load-info-json`), so the video isn't looked up again. If its stream links have expired (after a few hours, e.g. a long-paused video), it retries once with a fresh lookup.
- It downloads the format of the audio track you have selected. The format id is the number at the start of the track title, e.g. "251 - audio only", so selecting a dubbed track transcribes that language.
- mpv's `ytdl-raw-options` (cookies, proxy, …) are passed to yt-dlp as well.
- The cache is keyed by the video's id, so different links to the same video (`youtu.be/…`, `watch?v=…&t=90`, playlist entries) share one cache entry.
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
<key>/<source>/transcript.json   raw word-level transcript
               source.ass        transcript subtitle
               tr.<lang>.json    translation + glossary + cost
               tr.<lang>.ass     translated subtitle
```

- `<key>` for a local file is a hash of its size plus its first and last 64 KiB, so renaming or moving the file keeps its cache.
- For a yt-dlp video, `<key>` is `yt-<site>-<video id>`. Other URLs are keyed by the URL.
- `<source>` identifies the audio track: `speech-a<track>-<lang>` for files, `speech-yt-<lang>` for yt-dlp videos.

## Notes and limitations

- If the detected spoken language equals the target, there's no translation; the transcript is used as is. MAI reports one language per file, so occasional foreign-language scenes in, say, an English film aren't translated.
- `sub-ass-override=force` replaces our styles with your sub-* settings, which loses the speaker colours (the rest of the style already matches).
- Speaker numbers restart at the start of each upload chunk (only films over ~1 h 40 m at 32 kbps are split), so a speaker's colour can change at a chunk boundary.

## Development

Pure modules (`segment`, `ass`, `translate`, `sse`, `hash`, `langcodes`, `textutil`, and the helpers in `ytdl`) have tests that run inside mpv against real MAI and yt-dlp responses in `test/fixtures/`:

```sh
TEST_ROOT=$PWD mpv --no-config --idle=once --vo=null --ao=null --msg-level=all=no,run=info --script=test/run.lua
```

- `test/fake_job.lua` drives the progress panel with a simulated job (no API calls).
- `test/e2e.lua` runs real command sequences, e.g. `E2E_ACTIONS=generate,regenerate,generate:de` (see the file header).

`PLAN.md` has the design and the API probe results behind the choices.
