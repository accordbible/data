# Setup & Usage Guide — verse-by-verse MP3 audio scripts

Everything in this folder scripts the same pipeline with six interchangeable speech engines. This guide covers installing each engine, preparing the sources, and running the batch scripts.

## 0. What the scripts do (common behaviour)

Every script reads one bible/book range and writes one MP3 per verse:

```
<AUDIO_ROOT>/<BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
```

Example: `/Users/admin/accordbible/data/audio/bibles/CUV/default/1_1/CUV_1_1_3.mp3`.
A `README.md` is written into each `<BIBLE>/default/` folder. This mirrors the
layout of the NET audio collection.

### Where verse text comes from

For a given bible NAME, the first available source is used:

1. `/Users/admin/accordbible/data/bibles/<NAME>.bible` — SQLite database
   (`VersesPlain` table; if absent, the `Verses` table). Both `others/`
   subfolders can be reached with `BIBLES_DIR=.../data/bibles/others`.
2. `19_LXX_audio/<NAME>.csv` — tab-separated CSV fallback
   (book, chapter, verse, text).

Before synthesis the text is cleaned identically in all scripts:

- HTML tags stripped (`<en id="wh1">In</en>` → `In`, also `<i>`, `<br/>`, …)
- ULT-style `{...}` implied-word marks removed
- common HTML entities decoded (`&quot;`, `&apos;`, `&#39;`, `&nbsp;`, `&amp;`)
- leaked `-<number>` tokens at the start of a verse removed
  (a leading dash would be parsed as a CLI flag / read oddly)
- runs of spaces collapsed; leading/trailing spaces trimmed
- empty verses skipped entirely

### Guarantee set (identical in all scripts)

- **Resume**: existing non-empty MP3s are never regenerated; re-running the
  same command continues where the previous run stopped — safe after Ctrl-C,
  crashes, or power loss
- **Atomic writes**: synthesis goes to `<verse>.part.mp3` first and is renamed
  on completion; interrupted runs never leave corrupt files at final paths,
  and leftover `.part*` files are swept at the next start
- **Watchdog**: each TTS attempt is abandoned after `TTS_TIMEOUT` seconds so a
  hung request cannot stall the batch
- **Failure report**: at the end, `failed this run: N` plus the list of failed
  verses (first 20); failures are retried automatically by the next run;
  `.errors.log` is refreshed each run; the script exits with `2` on failure,
  `0` on success
- **Read-only sources**: `.bible` databases are opened with `sqlite3 -readonly`

### System requirements (all engines)

- macOS with Ollama-capable or pip-capable python (scripts were tested on Apple Silicon)
- `sqlite3` (bundled with macOS), `ffmpeg` (`brew install ffmpeg`), `python3`
- UTF-8 Terminal (default) so Hebrew/Cantonese/Greek arguments behave

## 1. Engine A — Ollama phonon (`build_audio.sh`)

Best for: English, Greek (any of the CSV sources or an English-marks bible).

### Setup

```bash
# 1. install Ollama (Download / brew install ollama) and keep it running
brew install ollama          # or install the app; then start `ollama serve`

# 2. install the phonon model (first time only)
ollama pull phonon
ollama list                  # should show phonon:latest
```

### Usage

```bash
cd /Users/admin/dev/LXX-Rahlfs-1935/19_LXX_audio/scripts

./build_audio.sh ABT-LXX             # whole CSV corpus (28,861 verses)
./build_audio.sh ABT-LXX-a           # appendix (1,475 verses)
./build_audio.sh ABT-LXX 1 5         # book range only
ULT=...                              # not for ULT — see generic sources:
./build_audio.sh ULT 40 66           # also works: reads ULT.bible VersesPlain
```

Options: `VOICE=Edwin` (default), `WORKERS=3`, `RETRY=2`, `TTS_TIMEOUT=180`,
`LIMIT`, `CSV_DIR`, `BIBLES_DIR`, `AUDIO_ROOT`.

Single-verse helper:

```bash
source scripts/phonon-mp3.sh
phonon-mp3 "Hello from Ollama."                # -> speech.mp3, voice Edwin
phonon-mp3 "Hello." out.mp3 Easton             # explicit voice + filename
```

Voice catalogue: https://huggingface.co/gradium/phonon-voices

## 2. Engine B — cantonese.dev GGUF (`build_audio_canto.sh`)

Best for: Cantonese reading of Chinese bibles (e.g. CUV) with selectable voices.

### Setup

```bash
pip install ggk                          # the GGUF runtime (Metal auto-enabled on macOS)
```

```troubleshooting on Linux
CC=gcc CXX=g++ pip install ggk
```

Model files (see https://cantonese.dev for current links):

| File | Role |
|---|---|
| `cantonese-1.2-0.6b-q8_0.gguf` | talker (text → speech codes), ~1 GB |
| `tts-tokenizer-12hz-q8_0.gguf` | 12 Hz codec (speech codes → audio), ~0.3 GB |
| `pig_cantonese_0.6b_adapter-test-f16.gguf` | voice LoRA adapter, ~40 MB |

Start the server (default port 8888):

```bash
ggk -m cantonese-1.2-0.6b-q8_0.gguf \
    --adapter pig_cantonese_0.6b_adapter-test-f16.gguf \
    --codec-model tts-tokenizer-12hz-q8_0.gguf \
    --serve --port 8888
```

### Usage

```bash
./build_audio_canto.sh CUV        # entire bible via http://127.0.0.1:8888
./build_audio_canto.sh CUV 40 66  # NT only
```

Options: `SERVER_URL`, `API_KEY` (if server started with `--api-key`),
`VOICE` (plain-language voice description or a cloned-voice name; empty =
server default), `INSTRUCTIONS`, `SEED=42` (deterministic; `-1` = random),
`FORMAT=mp3`, `WORKERS=2`, `RETRY`, `TTS_TIMEOUT=600`, `LIMIT`,
`BIBLES_DIR`, `CSV_DIR`, `AUDIO_ROOT`.

If the server is not running the script says so and exits — start it, then
re-run (it resumes).

## 3. Engine C — canto-tts ONNX (`build_audio_canto_tts.sh`)

Best for: fastest Cantonese; no server and no model management at all.

### Setup

```bash
pip install canto-tts          # once; weights auto-cache on first run
```

Synthesis runs in-process; nothing else to start.

### Usage

```bash
./build_audio_canto_tts.sh CUV        # whole bible
./build_audio_canto_tts.sh CUV 40 66  # NT only
WORKERS=4 ./build_audio_canto_tts.sh CUV 1 20
```

Options: `WORKERS=2` (each worker process loads the ONNX model once and then
works through its chunk), `RETRY=2`, `TTS_TIMEOUT=600` (per-verse SIGALRM),
`LIMIT`, `CANTO_TTS_CHECKPOINT=/path` (custom ONNX weights), directory
overrides.

Voice: the checkpoint ships **one baked voice** (no selection/cloning).
Output is 48 kHz stereo WAV internally, converted to mp3 with ffmpeg.
Measured on this machine: ~4 s wall time per verse.

## 4. Engine D — MamboTTS (`build_audio_mambo.sh`)

Best for: Hebrew, including niqqud (diacritics), Hebrew numbers/dates, mixed
Hebrew/English. MIT-licensed, fully offline.

### Setup

Either the desktop app (its sidecar serves the HTTP API) or the FastAPI
server. First launch downloads the BlueV3 model + RenikudPlus phonemizer
(~1.7 GB, one time).

```bash
# FastAPI/headless variant:
MAMBOTTS_MODEL_DIR=.../models/bluev3-3.0.1 \
MAMBOTTS_RENIKUD_PATH=.../renikud-plus.onnx \
  uvicorn mambotts_server:app --port 8080
```

### Usage

```bash
./build_audio_mambo.sh OHGB    # whole Hebrew bible (OHGB.bible)
./build_audio_mambo.sh OHGB 1 1
LANGUAGE=auto ./build_audio_mambo.sh OGNT 40 41   # Greek NT, language auto-detected
VOICE=Noa ./build_audio_mambo.sh OHGB 1 1
```

Options: `SERVER_URL=http://127.0.0.1:8080`, `VOICE` (empty = Shira; others:
Maya, Noa, Lily, Tamar, Yael, Emma, Sara, Adam, Daniel, David, Jonathan,
Ethan, Michael, Ariel), `LANGUAGE=he`, `SPEED` (0.5–2.0; empty = natural),
`STEPS` (0–32 flow-matching steps; 0 = engine default 8), `WORKERS=1` (the
server queues synthesis), `RETRY`, `TTS_TIMEOUT=600`, `LIMIT`, directory
overrides.

Note: the API returns WAV; the script converts to mp3 with ffmpeg.

## 5. Engine E — Ekho TTS (`build_audio_ekho.sh`)

Best for: fast, lightweight, fully offline Cantonese or Mandarin (also supports
Toisanese and Hakka) without a server or GPU.

### Setup

`ekho` is not in Ubuntu's `apt` repositories or Homebrew, so on Linux build it
from source (`hgneng/ekho` `v9.0`):

```bash
# 1. install build dependencies (Ubuntu/Debian)
sudo apt update
sudo apt install -y build-essential autoconf automake libtool texinfo git \
  libsndfile1-dev libpulse-dev libncurses5-dev \
  libmp3lame-dev libespeak-ng-dev libmpg123-dev \
  libsonic-dev libutfcpp-dev

# 2. clone, build, and install into ~/.local (no sudo make install needed if ~/.local/bin is in PATH)
git clone --recursive --depth 1 --branch v9.0 https://github.com/hgneng/ekho.git
cd ekho
./autogen.sh
./configure --prefix="$HOME/.local"
make -j"$(nproc)"
make install

# 3. verify
ekho --version
ekho -v Cantonese -t wav -o /tmp/test.wav "你好" && ls -lh /tmp/test.wav
```

(`ffmpeg` is used to encode Ekho's WAV output to MP3; if `ffmpeg` is not
installed, the script falls back to `ekho -t mp3`.)

### Usage

```bash
./build_audio_ekho.sh CUV                         # whole bible, Cantonese (default)
VOICE=Mandarin ./build_audio_ekho.sh CUV          # whole bible, Mandarin
VOICE=Cantonese ./build_audio_ekho.sh CUV 40 66   # NT only
VOICE=Mandarin SPEED=10 ./build_audio_ekho.sh CUV 1 20
```

Options: `VOICE=Cantonese` (`Mandarin`, `Toisanese`, `Hakka`, …), `SPEED`
(`-50` to `300`), `PITCH` (`-100` to `100`), `VOLUME` (`-100` to `100`),
`WORKERS=4`, `RETRY=2`, `LIMIT`, `EKHO_BIN=ekho`, directory overrides.

## 6. Engine F — Microsoft Edge TTS (`build_audio_canto_edge.py` / `build_audio_mandarin_edge.py` / `build_audio_hebrew_edge.py` / `build_audio_greek_edge.py`)

Best for: high-quality online neural Cantonese (`zh-HK`), Mandarin (`zh-CN`),
Hebrew (`he-IL`), and Greek (`el-GR`) voices with zero local GPU/model setup
(requires internet access).

### Setup

```bash
pip install edge-tts
```

Both scripts automatically re-exec into `~/ai/bin/python3` (or `./.venv/bin/python3`)
if `edge_tts` is not in your default `python3`.

### Usage

```bash
# Cantonese (default voice: zh-HK-HiuGaaiNeural)
./build_audio_canto_edge.py CUV
./build_audio_canto_edge.py CUV 40 66 --voice zh-HK-HiuGaaiNeural --concurrency 3

# Mandarin (default voice: zh-CN-XiaoxiaoNeural)
./build_audio_mandarin_edge.py CUV
./build_audio_mandarin_edge.py CUV 40 66 --voice zh-CN-YunxiNeural --rate +5%

# Hebrew (default voice: he-IL-AvriNeural)
./build_audio_hebrew_edge.py OHGB 1 39
./build_audio_hebrew_edge.py OHGB 1 1 --voice he-IL-HilaNeural --limit 2

# Greek (default voice: el-GR-NestorasNeural; polytonic->monotonic normalized by default)
./build_audio_greek_edge.py OGNT 40 66
./build_audio_greek_edge.py LXX --bibles-dir "$HOME/accordbible/data/bibles/others" --voice el-GR-AthinaNeural --limit 2

# Word & lexeme audio from $HOME/accordbible/data/morphology.sqlite (deduplicated via .word_cache_edge/)
./build_audio_hebrew_word_edge.py          # OT books 1..39 -> $HOME/accordbible/data/audio/bibles/BHS5
./build_audio_greek_word_edge.py           # NT books 40..66 -> $HOME/accordbible/data/audio/bibles/OGNT
./build_audio_hebrew_word_edge.py 1 1 --dry-run
./build_audio_greek_word_edge.py 40 40 --limit 5 --rate -15%

# LXX word & lexeme audio from $HOME/accordbible/data/morphologyLXX.sqlite (main -> LXX, alternate -> LXX-a)
./build_audio_lxx_greek_word_edge.py
./build_audio_lxx_greek_word_edge.py --only main --dry-run
./build_audio_lxx_greek_word_edge.py --only alternate --limit 5

# Dry-run or 2-verse smoke test
./build_audio_canto_edge.py CUV 1 1 --dry-run
./build_audio_mandarin_edge.py CUV 1 1 --limit 2
```

Voices (tested against CUV):

| Voice | Gender | Status | Notes |
|---|---|---|---|
| `zh-HK-HiuGaaiNeural` | Female | Works (default) | Reliable on all tested CUV verses |
| `zh-HK-HiuMaanNeural` | Female | Avoid | Fails with `No audio was received` on many CUV verses (e.g. Gen 1:2, 1:7, 1:8, 1:11, 1:12) |
| `zh-HK-WanLungNeural` | Male | Avoid | Fails with `No audio was received` on tested CUV verses (e.g. Gen 1:7, 1:8) |
| `zh-CN-XiaoxiaoNeural` | Female | Works (default) | Mandarin |
| `zh-CN-XiaoyiNeural` | Female | Works | Mandarin |
| `zh-CN-YunjianNeural` | Male | Works | Mandarin |
| `zh-CN-YunxiNeural` | Male | Works | Mandarin |
| `zh-CN-YunxiaNeural` | Male | Works | Mandarin |
| `zh-CN-YunyangNeural` | Male | Works | Mandarin |
| `zh-CN-liaoning-XiaobeiNeural` | Female | Works | Mandarin (Liaoning) |
| `zh-CN-shaanxi-XiaoniNeural` | Female | Works | Mandarin (Shaanxi) |
| `he-IL-AvriNeural` | Male | Works (default) | Hebrew (tested on Genesis 1:1 with niqqud) |
| `he-IL-HilaNeural` | Female | Works | Hebrew (tested on Genesis 1:1 with niqqud) |
| `el-GR-NestorasNeural` | Male | Works (default) | Greek (polytonic normalized to monotonic by default) |
| `el-GR-AthinaNeural` | Female | Works | Greek (polytonic normalized to monotonic by default) |

Options: `--voice`, `--rate` (speech speed adjustment, e.g. `-15%` slower, `+0%`
default, `+10%` faster; word-level scripts key `.word_cache_edge/<voice>_<rate>/`
so different rates do not collide), `--concurrency` (`3`), `--retries` (`5`),
`--limit`, `--dry-run`, `--overwrite`, `--output-root`; verse scripts also accept
`--bibles-dir` and `--csv-dir`; word scripts also accept `--db` and `--cache-dir`;
Greek scripts also accept `--no-normalize`; `build_audio_lxx_greek_word_edge.py`
also accepts `--only main|alternate`.

## 7. Running strategies

### Smoke test a few verses before a long run

```bash
LIMIT=2 ./build_audio_mambo.sh OHGB 1   # generate only the first 2 missing verses
```

Then check the files with `ffprobe`/playback, and run the full command.

### Parallel terminals

Book ranges let you split work across terminals (any engine):

```bash
./build_audio.sh ABT-LXX 1 13    # terminal 1
./build_audio.sh ABT-LXX 14 27   # terminal 2
./build_audio.sh ABT-LXX 28 39   # terminal 3
```

Or one range per terminal for one bible while another engine works on a
different bible. Book-range arguments are `START_BOOK END_BOOK` (inclusive).

### Unattended runs

```bash
nohup ./build_audio_canto_tts.sh CUV > ~/cuv-canto-tts.log 2>&1 &
echo $?    # check the exit code after: 0 = complete, 2 = some verses failed
grep FAIL ~/cuv-canto-tts.log | tail   # what still needs a re-run
```

Progress is the `OK <path>` lines streaming in the log.

### Side-by-side engine comparison into one folder

Two engines writing the same bible clash on file names; separate them with
`AUDIO_ROOT`:

```bash
AUDIO_ROOT=/Users/admin/accordbible/data/audio/canto-gguf ./build_audio_canto.sh CUV 1 2
AUDIO_ROOT=/Users/admin/accordbible/data/audio/canto-onnx ./build_audio_canto_tts.sh CUV 1 2
AUDIO_ROOT=/Users/admin/accordbible/data/audio/mambo ./build_audio_mambo.sh OHGB 1 2
```

## 8. Troubleshooting

| Symptom | Fix |
|---|---|
| `... server not reachable` (canto / mambo) | start `ggk` / the MamboTTS app first; check the port; set `SERVER_URL` |
| `The 'canto-tts' package is not available` | `pip install canto-tts` |
| `ekho binary not found` | build & install Ekho `v9.0` (see Engine E) or set `EKHO_BIN=/path/to/ekho` |
| `CSV not found` / `Source not found` | the `.bible`/CSV does not exist for that name — `ls $BIBLES_DIR`; use `BIBLES_DIR=.../data/bibles/others` for LXX1, SBLGNT etc. |
| `FAIL <verse>.mp3` in the report | just re-run the same command; only missing/failed verses are retried; see `default/.errors.log` |
| `RETRY <verse> (timeout after …)` | engine overloaded or a stuck request; raise `TTS_TIMEOUT`, reduce `WORKERS`, retry later |
| Runs get slower over time | phonon/ggk: keep the engine warm (Ollama keeps a runner hot), or lower `WORKERS`; long first verse per session is model loading |
| Verse audio sounds like it starts mid-word | interrupted older run? that verse is only regenerated when the file is missing or zero bytes; delete the specific `.mp3` and re-run to redo it |
| Cannot see Chinese/Hebrew properly in output | nothing to fix — files are UTF-8 JSON internally; only the console needs a Unicode font |

## 9. Engine quick reference

| | Script | Engine | Needs server? | Voice choice | Languages |
|---|---|---|---|---|---|
| A | `build_audio.sh` | Ollama phonon | Ollama daemon | any phonon voice | English (CSV: Greek text) |
| B | `build_audio_canto.sh` | cantonese.dev GGUF via ggk | yes (port 8888) | voice design/cloning, SEED-deterministic | Cantonese + English |
| C | `build_audio_canto_tts.sh` | canto-tts ONNX SDK | no | single baked voice | Cantonese + English |
| D | `build_audio_mambo.sh` | MamboTTS / BlueTTS | yes (port 8080) | 15 voices incl. Shira | Hebrew (niqqud!), English, he/en mixed, es/de/it/ru |
| E | `build_audio_ekho.sh` | Ekho TTS | no | Cantonese, Mandarin, Toisanese, Hakka | Cantonese, Mandarin |
| F | `build_audio_canto_edge.py` / `build_audio_mandarin_edge.py` / `build_audio_hebrew_edge.py` / `build_audio_greek_edge.py` | Microsoft Edge TTS (`edge-tts`) | online API | `zh-HK-*Neural` / `zh-CN-*Neural` / `he-IL-*Neural` / `el-GR-*Neural` | Cantonese, Mandarin, Hebrew, Greek |

See `README.md` in this folder for the same information organised around the
data files.
