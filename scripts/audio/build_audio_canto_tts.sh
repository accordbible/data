#!/usr/bin/env bash
#
# build_audio_canto_tts.sh — Cantonese verse-by-verse MP3 audio via the
# canto-tts Python SDK (typangaa/canto-tts-nano, local ONNX, CPU-first).
#
# Layout and naming match the other scripts (NET convention):
#
#   <BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
#
# Verse text source (same rules as build_audio.sh):
#   /Users/admin/accordbible/data/bibles/<BIBLE>.bible  (SQLite: VersesPlain
#   table, falling back to the Verses table), else <CSV_DIR>/<BIBLE>.csv
# HTML tags / {...} marks / entities / leaked "-<number>" artifacts are
# stripped before synthesis.
#
# Usage:
#   ./build_audio_canto_tts.sh BIBLE [start_book] [end_book]
#
# Examples:
#   ./build_audio_canto_tts.sh CUV                  # whole bible, read in Cantonese
#   ./build_audio_canto_tts.sh CUV 40 66            # New Testament only
#
# Prerequisite:
#   pip install canto-tts     (model weights auto-cache under ~/.cache/huggingface)
#
# Environment overrides:
#   WORKERS      number of python worker processes, each loading the model
#                once (default 2)
#   RETRY        retries per verse on failure (default 2)
#   TTS_TIMEOUT  seconds per synthesis attempt before it is abandoned
#                (default 600; SIGALRM-based)
#   LIMIT        only generate the first n missing verses (smoke-testing)
#   CANTO_TTS_CHECKPOINT  optional path overriding the ONNX weights location
#                (passes through to the SDK)
#   BIBLES_DIR=... / CSV_DIR=... / AUDIO_ROOT=...
#
# Differences vs build_audio_canto.sh (cantonese.dev / ggk):
#   - ONNX (not GGUF), runs directly in-process; no server needed
#   - single baked voice only (no voice selection/cloning)
#   - 48 kHz stereo WAV internally, converted to mp3 with ffmpeg
#   - each python worker loads the model once and processes a chunk of verses
#
# Resume-safe and atomic: existing non-empty mp3s are skipped; audio lands at
# "<verse>.part.mp3" and is renamed only when complete.

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WORKERS="${WORKERS:-2}"
RETRY="${RETRY:-2}"
TTS_TIMEOUT="${TTS_TIMEOUT:-600}"
LIMIT="${LIMIT:-0}"
BIBLES_DIR="${BIBLES_DIR:-$HOME/accordbible/data/bibles}"
CSV_DIR="${CSV_DIR:-$HOME/dev/LXX-Rahlfs-1935/19_LXX_audio}"
AUDIO_ROOT="${AUDIO_ROOT:-$HOME/accordbible/data/audio/bibles}"

BIBLE="${1:?Usage: $0 BIBLE [start_book] [end_book]}"
START_BOOK="${2:-0}"
END_BOOK="${3:-999999}"
START_BOOK="${START_BOOK:-0}"

# import check — fail early with instructions
if ! python3 -c "import canto_tts" >/dev/null 2>&1; then
  echo "The 'canto-tts' package is not available for python3." >&2
  echo "Install it with:  pip install canto-tts" >&2
  exit 1
fi
command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg not found in PATH" >&2; exit 1; }

# ---- Source resolution (same as build_audio.sh) --------------------------------
DB_FILE="$BIBLES_DIR/$BIBLE.bible"
CSV_FILE="$CSV_DIR/$BIBLE.csv"

if [ -f "$DB_FILE" ] && sqlite3 -readonly "$DB_FILE" \
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('VersesPlain','Verses');" \
      >/dev/null 2>&1; then
  SOURCE_KIND="db"
  SOURCE="$DB_FILE"
  if [ "$(sqlite3 -readonly "$DB_FILE" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='VersesPlain';")" -gt 0 ]; then
    TABLE="VersesPlain"
  else
    TABLE="Verses"
  fi
elif [ -f "$CSV_FILE" ]; then
  SOURCE_KIND="csv"
  SOURCE="$CSV_FILE"
  TABLE=""
else
  echo "Source not found: $DB_FILE (with VersesPlain/Verses table) or $CSV_FILE" >&2
  exit 1
fi

OUT_DEFAULT="$AUDIO_ROOT/$BIBLE/default"
mkdir -p "$OUT_DEFAULT"

# ---- README, written once ------------------------------------------------------
README="$OUT_DEFAULT/README.md"
if [ ! -f "$README" ]; then
  if [ "$SOURCE_KIND" = "db" ]; then
    TOTAL=$(sqlite3 -readonly "$DB_FILE" "SELECT COUNT(*) FROM $TABLE WHERE Book > 0;")
    SRC_DESC="$BIBLE.bible ($TABLE table, $TOTAL verses)"
  else
    TOTAL=$(wc -l < "$CSV_FILE" | tr -d ' ')
    SRC_DESC="$BIBLE.csv ($TOTAL verses)"
  fi
  cat > "$README" <<EOF
# MP3 Audio Bible - $BIBLE, Cantonese voice (canto-tts-nano ONNX, local)

MP3 audio bible, verse by verse, generated from the bible text ($SRC_DESC)
using the local "canto-tts" Python SDK (typangaa/canto-tts-nano, MOSS-TTS
Cantonese fine-tune, ONNX, single baked voice). Each MP3 file contains the
audio of a single verse read from the source text.

Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
EOF
fi

# ---- Build the per-bible to-do list (text / dir / file) ------------------------
TMP_ROWS="$(mktemp "${TMPDIR:-/tmp}/ctts_${BIBLE}_rows.XXXXXX")"
TMP_JOBS="$(mktemp "${TMPDIR:-/tmp}/ctts_${BIBLE}_jobs.XXXXXX")"
TTS_FAILS="$(mktemp "${TMPDIR:-/tmp}/ctts_${BIBLE}_fails.XXXXXX")"
WORKER_PY="$(mktemp "${TMPDIR:-/tmp}/ctts_${BIBLE}_worker.XXXXXX")"
trap 'rm -f "$TMP_ROWS" "$TMP_JOBS" "$TTS_FAILS" "$WORKER_PY"' EXIT

if [ "$SOURCE_KIND" = "db" ]; then
  sqlite3 -noheader -separator "$(printf '\t')" "$DB_FILE" "
    SELECT Book, Chapter, Verse,
           REPLACE(REPLACE(REPLACE(Scripture, char(13), ' '), char(10), ' '),
                   char(9), ' ')
    FROM $TABLE
    WHERE Book > 0 AND Book >= $START_BOOK AND Book <= $END_BOOK
    ORDER BY Book, Chapter, Verse;" > "$TMP_ROWS"
else
  cat "$CSV_FILE" > "$TMP_ROWS"
fi

awk -F'\t' \
    -v out="$OUT_DEFAULT" -v bible="$BIBLE" \
    -v start="$START_BOOK" -v end="$END_BOOK" '
  NF >= 4 && $1 >= start && $1 <= end && $4 != "" {
    text = $4
    for (i = 5; i <= NF; i++) text = text "\t" $i
    # strip HTML tags, {...} marks; decode basic entities
    gsub(/<[^>]*>/, "", text)
    gsub(/[{}]/, "", text)
    gsub(/&lt;/, "", text)
    gsub(/&gt;/, "", text)
    gsub(/&quot;/, "\"", text)
    gsub(/&apos;|&#0?39;/, "\047", text)
    gsub(/&nbsp;/, " ", text)
    gsub(/&amp;/, "\\&", text)
    # drop leaked "-<number>" artifacts at the start of a verse text
    sub(/^-+[[:space:]]*[0-9][0-9.,]*[[:space:]]*/, "", text)
    sub(/^-+$/, "", text)
    sub(/^[[:space:]-]+/, "", text)
    gsub(/ +/, " ", text)
    sub(/^ +/, "", text)
    sub(/ +$/, "", text)
    if (text == "") next
    dir  = out "/" $1 "_" $2
    file = dir "/" bible "_" $1 "_" $2 "_" $3 ".mp3"
    printf "%s\n%s\n%s\n", text, dir, file
  }' "$TMP_ROWS" > "$TMP_JOBS"

TOTAL_VERSES=$(awk 'END{print NR/3}' "$TMP_JOBS" | awk '{print int($1)}')
[ "$TOTAL_VERSES" -gt 0 ] 2>/dev/null || { echo "$BIBLE: nothing to process."; exit 0; }

LIMITED=""
if [ "$LIMIT" -gt 0 ] 2>/dev/null && [ "$LIMIT" -lt "$TOTAL_VERSES" ]; then
  TOTAL_VERSES="$LIMIT"
  LIMITED=" (LIMIT=$LIMIT)"
fi
echo "$BIBLE: $TOTAL_VERSES verse(s) in scope$LIMITED, $WORKERS worker(s)."

# ---- Python worker: loads the ONNX model once, processes a chunk ---------------
cat > "$WORKER_PY" <<'PYEOF'
import os, sys, signal, subprocess, traceback

jobs_path, chunk_start, chunk_len, retry, timeout = (
    sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]))
fails_log, tts_fails = sys.argv[6], sys.argv[7]

try:
    from canto_tts import CantoTTS
except Exception as e:
    print(f"FATAL cannot import canto_tts: {e}", flush=True)
    sys.exit(1)

try:
    tts = CantoTTS()
except Exception:
    traceback.print_exc()
    print("FATAL failed to initialise CantoTTS", flush=True)
    sys.exit(1)

lines = open(jobs_path, encoding="utf-8").read().splitlines()


class Timeout(Exception):
    pass


def _alarm(signum, frame):
    raise Timeout()


def cleanup(*paths):
    for p in paths:
        try:
            if p:
                os.remove(p)
        except FileNotFoundError:
            pass


def synthesize_verse(text, out_path):
    """One attempt: synthesize to temp wav, convert to mp3, rename atomically.
    Returns (ok, message)."""
    mp3_part = out_path + ".part.mp3"
    wav_part = out_path + ".part.wav"
    cleanup(mp3_part, wav_part)
    signal.signal(signal.SIGALRM, _alarm)
    signal.alarm(timeout)
    try:
        tts.synthesize(text, wav_part)
        if not os.path.exists(wav_part) or os.path.getsize(wav_part) == 0:
            raise RuntimeError("empty wav output")
        subprocess.run(
            ["ffmpeg", "-y", "-loglevel", "error", "-i", wav_part,
             "-codec:a", "libmp3lame", "-qscale:a", "2", mp3_part],
            check=True)
        if not os.path.exists(mp3_part) or os.path.getsize(mp3_part) == 0:
            raise RuntimeError("empty mp3 output")
        os.replace(mp3_part, out_path)
        return True, ""
    finally:
        signal.alarm(0)  # includes ffmpeg time; disable on the success/failure path
        cleanup(wav_part)


processed = 0
for i in range(chunk_start, min(chunk_start + chunk_len * 3, len(lines) - 2), 3):
    text, directory, out_path = lines[i], lines[i + 1], lines[i + 2]
    if os.path.exists(out_path) and os.path.getsize(out_path) > 0:
        print(f"SKIP {out_path}", flush=True)
        continue
    if os.path.exists(out_path):
        os.remove(out_path)  # zero-byte leftover

    attempt = 1
    while attempt <= retry:
        try:
            ok, msg = synthesize_verse(text, out_path)
        except Timeout:
            ok, msg = False, f"timeout after {timeout}s"
        except Exception as e:
            ok, msg = False, str(e)[:300]
        if ok:
            print(f"OK   {out_path}", flush=True)
            processed += 1
            break
        attempt += 1
        if attempt <= retry:
            print(f"RETRY {out_path} attempt {attempt}/{retry} ({msg})", flush=True)
    else:
        print(f"FAIL {out_path}  ({msg})", flush=True)
        with open(tts_fails, "a", encoding="utf-8") as fh:
            fh.write(out_path + "\n")
        with open(fails_log, "a", encoding="utf-8") as fh:
            fh.write(out_path + "\n")

print(f"WORKER-DONE processed={processed}", flush=True)
PYEOF

# ---- Run the worker pool -------------------------------------------------------
find "$OUT_DEFAULT" -type f -name '*.part.mp3' -o -name '*.part.wav' -delete
: > "$OUT_DEFAULT/.errors.log"

CHUNK=$(( (TOTAL_VERSES + WORKERS - 1) / WORKERS ))
pids=""
for w in $(seq 0 $((WORKERS - 1))); do
  START_IDX=$(( w * CHUNK * 3 ))
  LEN=$(( TOTAL_VERSES - w * CHUNK ))
  [ "$LEN" -gt 0 ] 2>/dev/null || break
  [ "$LEN" -gt "$CHUNK" ] && LEN="$CHUNK"
  python3 "$WORKER_PY" "$TMP_JOBS" "$START_IDX" "$LEN" "$RETRY" "$TTS_TIMEOUT" \
      "$OUT_DEFAULT/.errors.log" "$TTS_FAILS" &
  pids="$pids $!"
done
fail_workers=0
for pid in $pids; do
  wait "$pid" || fail_workers=$((fail_workers + 1))
done
[ "$fail_workers" -eq 0 ] || echo "⚠ $fail_workers worker(s) terminated abnormally — see output above." >&2

TOTAL_DONE=$(find "$OUT_DEFAULT" -name '*.mp3' -size +0c | wc -l | tr -d ' ')
FAILED_COUNT=$(wc -l < "$TTS_FAILS" | tr -d ' ')

echo ""
echo "$BIBLE: done."
echo "  - verses in scope this run:   $TOTAL_VERSES$LIMITED"
echo "  - failed this run:            $FAILED_COUNT"
echo "  - total mp3 files present:    $TOTAL_DONE in $OUT_DEFAULT"

if [ "$FAILED_COUNT" -gt 0 ] || [ "$fail_workers" -gt 0 ]; then
  if [ "$FAILED_COUNT" -gt 0 ]; then
    echo ""
    echo "  ⚠ The following verse(s) FAILED and need attention (re-run the"
    echo "    script to retry them):"
    head -20 "$TTS_FAILS" | sed 's/^/      /'
    REST=$((FAILED_COUNT - 20))
    [ "$REST" -gt 0 ] 2>/dev/null && echo "      … and $REST more (see $OUT_DEFAULT/.errors.log)" || true
    echo "  Full list: $OUT_DEFAULT/.errors.log"
  fi
  exit 2
fi
