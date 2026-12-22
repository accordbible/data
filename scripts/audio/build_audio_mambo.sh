#!/usr/bin/env bash
#
# build_audio_mambo.sh — Hebrew verse-by-verse MP3 audio via the local
# MamboTTS HTTP API (BlueTTS engine, offline, OpenAI-style /v1/audio/speech).
#
# Layout and naming match the other scripts (NET convention):
#
#   <BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
#
# Verse text source (same rules as build_audio.sh):
#   /Users/admin/accordbible/data/bibles/<BIBLE>.bible  (SQLite: VersesPlain
#   table, falling back to the Verses table), else <CSV_DIR>/<BIBLE>.csv
# HTML tags / {...} marks / entities / leaked "-<number>" artifacts are
# stripped before synthesis. Hebrew text (with or without niqqud) passes
# through unchanged — MamboTTS reads niqqud as written.
#
# Usage:
#   ./build_audio_mambo.sh BIBLE [start_book] [end_book]
#
# Examples:
#   ./build_audio_mambo.sh OHGB                     # whole Hebrew bible (default LANGUAGE=he)
#   ./build_audio_mambo.sh OHGB 1 1                 # Genesis only
#   LANGUAGE=auto ./build_audio_mambo.sh OGNT 40 41 # Greek NT: let MamboTTS pick the language
#   VOICE=Noa ./build_audio_mambo.sh OHGB 1 1       # pick a voice
#
# Prerequisite — run the MamboTTS server (desktop app sidecar, or the
# mambotts-py FastAPI server), then adjust SERVER_URL if not port 8080:
#   MAMBOTTS_MODEL_DIR=.../models/bluev3-3.0.1 \
#   MAMBOTTS_RENIKUD_PATH=.../renikud-plus.onnx \
#     uvicorn mambotts_server:app --port 8080
#
# Environment overrides:
#   SERVER_URL   MamboTTS API base URL (default http://127.0.0.1:8080)
#   VOICE        voice name (Maya, Noa, Lily, Tamar, Shira [default], Yael,
#                Emma, Sara, Adam, Daniel, David, Jonathan, Ethan, Michael,
#                Ariel); empty = engine default
#   LANGUAGE     language code (default "he"; "auto" also works)
#   SPEED        speech speed 0.5–2.0 (omitted = each voice's natural pace)
#   STEPS        flow-matching steps 0–32 (0 = engine default of 8)
#   WORKERS      concurrent requests (default 1; the server queues them)
#   RETRY        retries per verse on failure (default 2)
#   TTS_TIMEOUT  seconds per attempt before curl gives up (default 600)
#   LIMIT        only generate the first n missing verses (smoke-testing)
#   BIBLES_DIR=... / CSV_DIR=... / AUDIO_ROOT=...
#
# Resume-safe and atomic: existing non-empty mp3s are skipped; audio lands at
# "<verse>.part.mp3" and is renamed only when complete.

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SERVER_URL="${SERVER_URL:-http://127.0.0.1:8080}"
VOICE="${VOICE:-}"
LANGUAGE="${LANGUAGE:-he}"
SPEED="${SPEED:-}"
STEPS="${STEPS:-}"
WORKERS="${WORKERS:-1}"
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

JSON_PY='import json, sys
req = {"input": sys.argv[1], "voice": sys.argv[2], "language": sys.argv[3],
       "response_format": "wav", "input_is_phonemes": False}
if sys.argv[4]: req["speed"] = float(sys.argv[4])
if sys.argv[5]: req["steps"] = int(sys.argv[5])
sys.stdout.write(json.dumps(req, ensure_ascii=True))'

# ---- Server health check -------------------------------------------------------
HEALTH="$(curl -s --max-time 5 "$SERVER_URL/health" 2>/dev/null)"
[ -n "$HEALTH" ] || {
  echo "MamboTTS server not reachable at $SERVER_URL" >&2
  echo "Start the MamboTTS desktop app (its sidecar serves /v1/audio/speech)," >&2
  echo "or run the FastAPI server:" >&2
  echo "  uvicorn mambotts_server:app --port 8080" >&2
  echo "(then set SERVER_URL accordingly, e.g. SERVER_URL=http://127.0.0.1:<port>)" >&2
  exit 1
}
echo "Server ready: $SERVER_URL $HEALTH"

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
# MP3 Audio Bible - $BIBLE (MamboTTS / BlueTTS, voice: ${VOICE:-Shira})

MP3 audio bible, verse by verse, generated from the bible text ($SRC_DESC)
using the local MamboTTS server at $SERVER_URL (Hebrew/niqqud-aware, offline
BlueTTS engine). Each MP3 file contains the audio of a single verse read from
the source text.

Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
EOF
fi

# ---- Build the per-bible to-do list (text / dir / file) ------------------------
TMP_ROWS="$(mktemp "${TMPDIR:-/tmp}/mambo_${BIBLE}_rows.XXXXXX")"
TMP_JOBS="$(mktemp "${TMPDIR:-/tmp}/mambo_${BIBLE}_jobs.XXXXXX")"
TTS_FAILS="$(mktemp "${TMPDIR:-/tmp}/mambo_${BIBLE}_fails.XXXXXX")"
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

# ---- One worker: POST /v1/audio/speech (WAV) -> ffmpeg -> mp3 -------------------
TTS_WORKER='
  mkdir -p "$2" || exit 1
  tts_text="$1"
  while [ "${tts_text#-}" != "$tts_text" ]; do tts_text="${tts_text#-}"; done
  mp3_part="${3%.mp3}.part.mp3"
  wav_part="${3%.mp3}.part.wav"
  req="$(mktemp "${TMPDIR:-/tmp}/mambo_req.XXXXXX")" || exit 1
  attempt=1
  while [ "$attempt" -le "$RETRY" ]; do
    rm -f "$mp3_part" "$wav_part" "$req"
    python3 -c "$JSON_PY" "$tts_text" "$VOICE" "$LANGUAGE" "$SPEED" "$STEPS" > "$req" \
      || { attempt=$((attempt + 1)); continue; }
    if curl -s --max-time "$TTS_TIMEOUT" \
        -H "Content-Type: application/json" \
        --data-binary "@$req" \
        -o "$wav_part" \
        "$SERVER_URL/v1/audio/speech" && [ -s "$wav_part" ]; then
      if ffmpeg -y -loglevel error -i "$wav_part" \
            -codec:a libmp3lame -qscale:a 2 "$mp3_part" \
            && [ -s "$mp3_part" ] && mv "$mp3_part" "$3"; then
        echo "OK   $3"
        /bin/rm -f "$req" "$wav_part"
        exit 0
      fi
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -le "$RETRY" ] && sleep 3
  done
  /bin/rm -f "$req" "$mp3_part" "$wav_part"
  echo "FAIL $3"
  echo "$3" >> "$OUT_DEFAULT/.errors.log"
  echo "$3" >> "$TTS_FAILS"
'
export TTS_WORKER SERVER_URL VOICE LANGUAGE SPEED STEPS RETRY TTS_TIMEOUT \
       OUT_DEFAULT TTS_FAILS JSON_PY TMPDIR

# ---- Main loop: resume-safe + worker pool --------------------------------------
SKIPPED=0
GENERATED=0

find "$OUT_DEFAULT" -type f \( -name '*.part.mp3' -o -name '*.part.wav' \) -delete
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
