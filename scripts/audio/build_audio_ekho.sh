#!/usr/bin/env bash
#
# build_audio_ekho.sh — Cantonese or Mandarin verse-by-verse MP3 audio via Ekho TTS.
#
# Layout and naming match $HOME/accordbible/data/audio/bibles/NET:
#
#   <BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
#
# Verse text source (same rules as build_audio.sh):
#   $HOME/accordbible/data/bibles/<BIBLE>.bible  (SQLite: VersesPlain
#   table, falling back to the Verses table), else <CSV_DIR>/<BIBLE>.csv
# Only non-empty, tag-stripped, single-line text is sent to the engine.
#
# Usage:
#   ./build_audio_ekho.sh BIBLE [start_book] [end_book]
#
# Examples:
#   ./build_audio_ekho.sh CUV                         # whole bible, Cantonese (default)
#   VOICE=Mandarin ./build_audio_ekho.sh CUV          # whole bible, Mandarin
#   VOICE=Cantonese ./build_audio_ekho.sh CUV 40 66   # New Testament only
#   VOICE=Mandarin ./build_audio_ekho.sh CUV 1 1      # Genesis only
#
# Prerequisite — install Ekho (and ffmpeg for reliable WAV -> MP3 encoding):
#   https://www.eguidedog.net/ekho.php
#
# Environment overrides:
#   VOICE          Ekho voice: Cantonese (default), Mandarin, Toisanese, Hakka, ...
#   SPEED          delta speed (-50 to 300; omitted if empty)
#   PITCH          delta pitch (-100 to 100; omitted if empty)
#   VOLUME         delta volume (-100 to 100; omitted if empty)
#   WORKERS        concurrent ekho processes (default 4)
#   RETRY          retries per verse on failure (default 2)
#   LIMIT          only generate the first n missing verses (smoke-testing)
#   EKHO_BIN       path to ekho binary (default: ekho)
#   BIBLES_DIR=... / CSV_DIR=... / AUDIO_ROOT=...
#
# Resume-safe and atomic like build_audio.sh: existing non-empty mp3 files are
# skipped; audio is written to "<verse>.part.mp3" and renamed only on success.

set -o pipefail

VOICE="${VOICE:-Cantonese}"
SPEED="${SPEED:-}"
PITCH="${PITCH:-}"
VOLUME="${VOLUME:-}"
WORKERS="${WORKERS:-4}"
RETRY="${RETRY:-2}"
LIMIT="${LIMIT:-0}"
EKHO_BIN="${EKHO_BIN:-ekho}"
BIBLES_DIR="${BIBLES_DIR:-$HOME/accordbible/data/bibles}"
CSV_DIR="${CSV_DIR:-$HOME/dev/LXX-Rahlfs-1935/19_LXX_audio}"
AUDIO_ROOT="${AUDIO_ROOT:-$HOME/accordbible/data/audio/bibles}"

BIBLE="${1:?Usage: $0 BIBLE [start_book] [end_book]}"
START_BOOK="${2:-0}"
END_BOOK="${3:-999999}"

# ---- Dependency check ---------------------------------------------------------
if ! command -v "$EKHO_BIN" >/dev/null 2>&1; then
  echo "ekho binary not found: $EKHO_BIN" >&2
  echo "Install Ekho (https://www.eguidedog.net/ekho.php) or set EKHO_BIN=/path/to/ekho" >&2
  exit 1
fi

HAS_FFMPEG=0
if command -v ffmpeg >/dev/null 2>&1; then
  HAS_FFMPEG=1
fi

# ---- Source resolution (same as build_audio.sh) -------------------------------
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

# ---- README, written once -----------------------------------------------------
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
# MP3 Audio Bible - $BIBLE, $VOICE voice (Ekho TTS)

MP3 audio bible, verse by verse, generated from the bible text ($SRC_DESC)
using Ekho TTS (voice: $VOICE). Each MP3 file contains the audio of a single
verse read from the source text.

Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
EOF
fi

# ---- Build the per-bible to-do list (text / dir / file) -----------------------
TMP_ROWS="$(mktemp "${TMPDIR:-/tmp}/ekho_${BIBLE}_rows.XXXXXX")"
TMP_JOBS="$(mktemp "${TMPDIR:-/tmp}/ekho_${BIBLE}_jobs.XXXXXX")"
TTS_FAILS="$(mktemp "${TMPDIR:-/tmp}/ekho_${BIBLE}_fails.XXXXXX")"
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

# ---- One worker: ekho synthesis, optional ffmpeg MP3 encode, atomic write -----
TTS_WORKER='
  mkdir -p "$2" || exit 1
  tts_text="$1"
  while [ "${tts_text#-}" != "$tts_text" ]; do tts_text="${tts_text#-}"; done
  part="${3%.mp3}.part.mp3"
  wav="${3%.mp3}.part.wav"
  ekho_args=(-v "$VOICE")
  [ -n "$SPEED" ]  && ekho_args+=(-s "$SPEED")
  [ -n "$PITCH" ]  && ekho_args+=(-p "$PITCH")
  [ -n "$VOLUME" ] && ekho_args+=(-a "$VOLUME")

  attempt=1
  while [ "$attempt" -le "$RETRY" ]; do
    rm -f "$part" "$wav"
    if [ "$HAS_FFMPEG" -eq 1 ]; then
      if "$EKHO_BIN" "${ekho_args[@]}" -t wav -o "$wav" "$tts_text" >/dev/null 2>&1 \
          && [ -s "$wav" ] \
          && ffmpeg -loglevel error -y -i "$wav" -codec:a libmp3lame -q:a 4 -f mp3 "$part" \
          && [ -s "$part" ]; then
        rm -f "$wav"
        if mv "$part" "$3"; then
          echo "OK   $3"
          exit 0
        fi
      fi
    else
      if "$EKHO_BIN" "${ekho_args[@]}" -t mp3 -o "$part" "$tts_text" >/dev/null 2>&1 \
          && [ -s "$part" ]; then
        if mv "$part" "$3"; then
          echo "OK   $3"
          exit 0
        fi
      fi
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -le "$RETRY" ] && sleep 1
  done
  rm -f "$part" "$wav"
  echo "FAIL $3"
  echo "$3" >> "$OUT_DEFAULT/.errors.log"
  echo "$3" >> "$TTS_FAILS"
'
export TTS_WORKER EKHO_BIN HAS_FFMPEG VOICE SPEED PITCH VOLUME RETRY OUT_DEFAULT TTS_FAILS

# ---- Main loop: resume-safe + worker pool -------------------------------------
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
    sleep 0.2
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
