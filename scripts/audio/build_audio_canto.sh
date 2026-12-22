#!/usr/bin/env bash
#
# build_audio_canto.sh — Cantonese verse-by-verse MP3 audio via the local
# cantonese.dev TTS server (GGUF, ggk runtime, OpenAI-compatible speech API).
#
# Layout and naming match /Users/admin/accordbible/data/audio/bibles/NET:
#
#   <BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
#
# Verse text source (same rules as build_audio.sh):
#   /Users/admin/accordbible/data/bibles/<BIBLE>.bible  (SQLite: VersesPlain
#   table, falling back to the Verses table), else <CSV_DIR>/<BIBLE>.csv
# Only non-empty, tag-stripped, single-line text is sent to the engine.
#
# Usage:
#   ./build_audio_canto.sh BIBLE [start_book] [end_book]
#
# Examples:
#   ./build_audio_canto.sh CUV                  # whole bible, read in Cantonese
#   ./build_audio_canto.sh CUV 40 66            # New Testament only
#   ./build_audio_canto.sh CUV 1 1              # Genesis only
#
# Prerequisite — start the local GGUF server first (see https://cantonese.dev):
#   pip install ggk
#   ggk -m cantonese-1.2-0.6b-q8_0.gguf \
#       --adapter pig_cantonese_0.6b_adapter-test-f16.gguf \
#       --codec-model tts-tokenizer-12hz-q8_0.gguf \
#       --serve --port 8888
#
# Environment overrides:
#   SERVER_URL     speech API base URL (default http://127.0.0.1:8888)
#   API_KEY        bearer token, if the server was started with --api-key
#   VOICE          voice description / cloned-voice name (omitted if empty =
#                  the server's default voice)
#   INSTRUCTIONS   optional style instruction appended to the voice
#   SEED           sampling seed for deterministic output (default 42; -1 = random)
#   FORMAT         response_format: mp3 (default), wav, pcm
#   WORKERS        concurrent requests (default 2; the server queues them)
#   RETRY          retries per verse on failure (default 2)
#   TTS_TIMEOUT    seconds per attempt before curl gives up (default 600;
#                  CPU generation of a ~20 s verse can be slow)
#   LIMIT          only generate the first n missing verses (smoke-testing)
#   BIBLES_DIR=... / CSV_DIR=... / AUDIO_ROOT=...
#
# Resume-safe and atomic like build_audio.sh: existing non-empty mp3 files are
# skipped; audio is written to "<verse>.part.mp3" and renamed only on success.

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SERVER_URL="${SERVER_URL:-http://127.0.0.1:8888}"
API_KEY="${API_KEY:-}"
VOICE="${VOICE:-}"
INSTRUCTIONS="${INSTRUCTIONS:-}"
SEED="${SEED:-42}"
FORMAT="${FORMAT:-mp3}"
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

JSON_PY='import json, sys
req = {"input": sys.argv[1], "response_format": sys.argv[2], "seed": int(sys.argv[3])}
if sys.argv[4]: req["voice"] = sys.argv[4]
if sys.argv[5]: req["instructions"] = sys.argv[5]
sys.stdout.write(json.dumps(req, ensure_ascii=True))'

# ---- Server health check ------------------------------------------------------
HEALTH="$(curl -s --max-time 5 "$SERVER_URL/health" 2>/dev/null)"
[ -n "$HEALTH" ] || {
  echo "Cantonese TTS server not reachable at $SERVER_URL" >&2
  echo "Start it first, e.g.:" >&2
  echo "  ggk -m cantonese-1.2-0.6b-q8_0.gguf \\" >&2
  echo "      --adapter pig_cantonese_0.6b_adapter-test-f16.gguf \\" >&2
  echo "      --codec-model tts-tokenizer-12hz-q8_0.gguf --serve --port 8888" >&2
  exit 1
}
echo "Server ready: $SERVER_URL $HEALTH"

# ---- Source resolution (same as build_audio.sh) --------------------------------
DB_FILE="$BIBLES_DIR/$BIBLE.bible"
CSV_FILE="$CSV_DIR/$BIBLE.csv"
START_BOOK="${START_BOOK:-0}"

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
# MP3 Audio Bible - $BIBLE, Cantonese voice (cantonese.dev local GGUF via ggk)

MP3 audio bible, verse by verse, generated from the bible text ($SRC_DESC)
using the local cantonese.dev Cantonese GGUF TTS served by the ggk runtime at
$SERVER_URL. Each MP3 file contains the audio of a single verse read from the
source text.

Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
EOF
fi

# ---- Build the per-bible to-do list (text / dir / file) ------------------------
TMP_ROWS="$(mktemp "${TMPDIR:-/tmp}/canto_${BIBLE}_rows.XXXXXX")"
TMP_JOBS="$(mktemp "${TMPDIR:-/tmp}/canto_${BIBLE}_jobs.XXXXXX")"
TTS_FAILS="$(mktemp "${TMPDIR:-/tmp}/canto_${BIBLE}_fails.XXXXXX")"
trap 'rm -f "$TMP_ROWS" "$TMP_JOBS" "$TTS_FAILS"' EXIT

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

# ---- One worker: POST /v1/audio/speech, atomic write, retries -------------------
# JSON is built with python3 into a UTF-8 file (never inline) so that Chinese
# characters survive curl intact regardless of shell/terminal encoding.
TTS_WORKER='
  mkdir -p "$2" || exit 1
  tts_text="$1"
  while [ "${tts_text#-}" != "$tts_text" ]; do tts_text="${tts_text#-}"; done
  part="${3%.mp3}.part.mp3"
  req="$(mktemp "${TMPDIR:-/tmp}/canto_req.XXXXXX")" || exit 1
  attempt=1
  while [ "$attempt" -le "$RETRY" ]; do
    rm -f "$part" "$req"
    python3 -c "$JSON_PY" "$tts_text" "$FORMAT" "$SEED" "$VOICE" "$INSTRUCTIONS" > "$req" || { attempt=$((attempt+1)); continue; }
    if curl -s --max-time "$TTS_TIMEOUT" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $API_KEY" \
        --data-binary "@$req" \
        -o "$part" \
        "$SERVER_URL/v1/audio/speech" && [ -s "$part" ]; then
      if mv "$part" "$3"; then
        echo "OK   $3"
        /bin/rm -f "$req"
        exit 0
      fi
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -le "$RETRY" ] && sleep 3
  done
  /bin/rm -f "$req" "$part"
  echo "FAIL $3"
  echo "$3" >> "$OUT_DEFAULT/.errors.log"
  echo "$3" >> "$TTS_FAILS"
'
export TTS_WORKER SERVER_URL API_KEY VOICE INSTRUCTIONS FORMAT SEED RETRY \
       TTS_TIMEOUT OUT_DEFAULT TTS_FAILS JSON_PY TMPDIR

# ---- Main loop: resume-safe + worker pool --------------------------------------
SKIPPED=0
GENERATED=0

find "$OUT_DEFAULT" -type f -name '*.part.mp3' -delete
: > "$OUT_DEFAULT/.errors.log"

while IFS= read -r job_text \
   && IFS= read -r job_dir \
   && IFS= read -r job_file; do
  if [ -s "$job_file" ]; then
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  rm -f "$job_file"

  if [ "$LIMIT" -gt 0 ] 2>/dev/null && [ "$GENERATED" -ge "$LIMIT" ]; then
    echo "LIMIT=$LIMIT reached, stopping (run again to continue)."
    break
  fi

  while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$WORKERS" ]; do
    sleep 0.5
  done

  bash -c "$TTS_WORKER" worker "$job_text" "$job_dir" "$job_file" &

  GENERATED=$((GENERATED + 1))
done < "$TMP_JOBS"
wait

TOTAL_DONE=$(find "$OUT_DEFAULT" -name '*.mp3' -size +0c | wc -l | tr -d ' ')
FAILED_COUNT=$(wc -l < "$TTS_FAILS" | tr -d ' ')

echo ""
echo "$BIBLE: done."
echo "  - skipped (already present): $SKIPPED"
echo "  - generated this run:        $GENERATED"
echo "  - failed this run:           $FAILED_COUNT"
echo "  - total mp3 files present:   $TOTAL_DONE in $OUT_DEFAULT"

if [ "$FAILED_COUNT" -gt 0 ]; then
  echo ""
  echo "  ⚠ The following verse(s) FAILED and need attention (re-run the"
  echo "    script to retry them):"
  head -20 "$TTS_FAILS" | sed 's/^/      /'
  REST=$((FAILED_COUNT - 20))
  [ "$REST" -gt 0 ] 2>/dev/null && echo "      … and $REST more (see $OUT_DEFAULT/.errors.log)" || true
  echo "  Full list: $OUT_DEFAULT/.errors.log"
  exit 2
fi
