#!/usr/bin/env bash
#
# build_audio.sh — generate verse-by-verse MP3 audio, reproducing the folder
# structure and naming convention of $HOME/accordbible/data/audio/bibles/NET:
#
#   <BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
#
# Verse text is read from the VersesPlain table of the SQLite bible database
# $HOME/accordbible/data/bibles/<BIBLE>.bible (e.g. ULT.bible); if that
# table does not exist, the script falls back to the plain Verses table.
# All HTML tags (e.g. <en id="...">...</en>) and {...} implied-word marks are
# stripped from the verse text before it is passed to the speech engine. If no
# .bible file exists either, the script falls back to the CSV
# <CSV_DIR>/<BIBLE>.csv (columns: book, chapter, verse, text).
#
# Usage:
#   ./build_audio.sh BIBLE [start_book] [end_book]
#
# Examples:
#   ./build_audio.sh ULT                  # all books from ULT.bible
#   ./build_audio.sh ULT 40 66            # New Testament only
#   ./build_audio.sh ABT-LXX 1 5          # book range via CSV fallback
#
# Environment overrides:
#   WORKERS=N      concurrent TTS jobs (default 3; WORKERS=1 = fully sequential)
#   VOICE=x        phonon voice (default Edwin)
#   RETRY=n        retries per verse on failure (default 2)
#   TTS_TIMEOUT=s  max seconds per phonon attempt (default 180); guards against
#                  a hung ollama request stalling the whole batch
#   LIMIT=n        only generate the first n missing verses (for smoke-testing)
#   BIBLES_DIR=... / CSV_DIR=... / AUDIO_ROOT=...
#
# Safe to re-run: existing non-empty mp3 files are skipped, and zero-byte
# leftovers from killed runs are regenerated.

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Use the phonon-mp3() function from phonon-mp3.sh (default voice: Edwin).
# shellcheck source=phonon-mp3.sh
source "$SCRIPT_DIR/phonon-mp3.sh"

VOICE="${VOICE:-Easton}"
WORKERS="${WORKERS:-3}"
RETRY="${RETRY:-2}"
TTS_TIMEOUT="${TTS_TIMEOUT:-180}"
LIMIT="${LIMIT:-0}"
BIBLES_DIR="${BIBLES_DIR:-$HOME/accordbible/data/bibles}"
CSV_DIR="${CSV_DIR:-$HOME/dev/LXX-Rahlfs-1935/19_LXX_audio}"
AUDIO_ROOT="${AUDIO_ROOT:-$HOME/accordbible/data/audio/bibles}"

BIBLE="${1:?Usage: $0 BIBLE [start_book] [end_book]}"
START_BOOK="${2:-0}"
END_BOOK="${3:-999999}"

# Source resolution: prefer <BIBLE>.bible (SQLite, VersesPlain table, with
# Verses as fallback); fall back to <BIBLE>.csv.
DB_FILE="$BIBLES_DIR/$BIBLE.bible"
CSV_FILE="$CSV_DIR/$BIBLE.csv"
START_BOOK="${START_BOOK:-0}"

if [ -f "$DB_FILE" ] && sqlite3 -readonly "$DB_FILE" \
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('VersesPlain','Verses');" \
      >/dev/null 2>&1; then
  SOURCE_KIND="db"
  SOURCE="$DB_FILE"
  # Prefer VersesPlain; fall back to Verses when it is absent.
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

# ---- README, matching the NET layout (one per bible, written once) -----------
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
# MP3 Audio Bible - $BIBLE (phonon voice: $VOICE)

MP3 audio bible, verse by verse, generated from the Septuagint/bible text
($SRC_DESC) using the local Ollama "phonon" speech model (default voice:
$VOICE) and ffmpeg. Each MP3 file contains the audio of a single verse read
from the source text.

Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3
EOF
fi

# ---- Build the per-bible to-do list (text / dir / file) ----------------------
TMP_ROWS="$(mktemp "${TMPDIR:-/tmp}/build_audio_${BIBLE}_rows.XXXXXX")"
TMP_JOBS="$(mktemp "${TMPDIR:-/tmp}/build_audio_${BIBLE}_jobs.XXXXXX")"
TTS_FAILS="$(mktemp "${TMPDIR:-/tmp}/build_audio_${BIBLE}_fails.XXXXXX")"
trap 'rm -f "$TMP_ROWS" "$TMP_JOBS" "$TTS_FAILS"' EXIT

# Produce flat rows: book \t chapter \t verse \t text (single-line text).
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
    # join any accidental extra columns back into the text
    text = $4
    for (i = 5; i <= NF; i++) text = text "\t" $i
    # strip all HTML tags (e.g. <en id="wh1">In</en> -> In, <br/>, ...),
    # ULT-style {...} implied-word marks, [...] / [[...]] text-critical
    # brackets, and * / * * * section-break dinkuses (phonon rejects them
    # with "input has no text to speak"), then decode basic entities
    gsub(/<[^>]*>/, "", text)
    gsub(/[][{}*]/, "", text)
    gsub(/&lt;/, "", text)
    gsub(/&gt;/, "", text)
    gsub(/&quot;/, "\"", text)
    gsub(/&apos;|&#0?39;/, "\047", text)
    gsub(/&nbsp;/, " ", text)
    gsub(/&amp;/, "\\&", text)
    # drop leaked "-<number>" artifacts at the very start of a verse text
    # (seen in UST: "-5 Yahweh told Moses...", "-21 Moses and Aaron counted...")
    sub(/^-+[[:space:]]*[0-9][0-9.,]*[[:space:]]*/, "", text)
    sub(/^-+$/, "", text)
    sub(/^[[:space:]-]+/, "", text)
    # drop trailing dashes (ASCII -, en-dash –, em-dash —, horizontal bar ―);
    # after sentence-ending punctuation (? / ! / .) a trailing dash forms an
    # empty chunk that phonon rejects with "input has no text to speak"
    sub(/([[:space:]]|—|–|―|-)+$/, "", text)
    # collapse space between sentence-ending punctuation and a closing quote or
    # paren (e.g. "blood? ”" -> "blood?”"); otherwise phonon splits on "? " and
    # rejects the trailing quote as an empty chunk
    while (match(text, /[.?!][[:space:]]+(”|’|"|\047|\))/)) {
      p = substr(text, RSTART, 1)
      m = substr(text, RSTART, RLENGTH)
      sub(/^[.?!][[:space:]]+/, "", m)
      text = substr(text, 1, RSTART - 1) p m substr(text, RSTART + RLENGTH)
    }
    gsub(/ +/, " ", text)
    sub(/^ +/, "", text)
    sub(/ +$/, "", text)
    if (text == "") next
    dir  = out "/" $1 "_" $2
    file = dir "/" bible "_" $1 "_" $2 "_" $3 ".mp3"
    # One field per line: verse text is single-line here, so it never
    # contains a newline. (macOS awk cannot printf NUL bytes.)
    printf "%s\n%s\n%s\n", text, dir, file
  }' "$TMP_ROWS" > "$TMP_JOBS"

# ---- One worker (runs as its own process so that the /tmp/phonon-$$ wav in
# phonon-mp3() gets a unique pid per job, avoiding collisions when WORKERS > 1)
TTS_WORKER='
  source "$SCRIPT_DIR/phonon-mp3.sh"
  mkdir -p "$2" || exit 1
  # Never let the text start with "-": ollama would parse it as a CLI flag.
  # A leading dash cannot be spoken meaningfully, so just remove it.
  tts_text="$1"
  while [ "${tts_text#-}" != "$tts_text" ]; do tts_text="${tts_text#-}"; done
  # one TTS attempt with a watchdog, so a hung ollama request cannot stall the
  # whole batch. Audio is written to "<verse>.part.mp3" and renamed only on
  # success, so an interrupted run never leaves a half-written mp3 at the
  # final path (.part.mp3 keeps the ffmpeg format detection happy).
  attempt_tts() {
    phonon-mp3 "$tts_text" "${3%.mp3}.part.mp3" "$VOICE" >/dev/null 2>&1 &
    local pid=$!
    ( sleep "$TTS_TIMEOUT"; kill -9 "$pid" 2>/dev/null ) &
    local dog=$!
    wait "$pid"; local rc=$?
    kill "$dog" 2>/dev/null
    wait "$dog" 2>/dev/null
    [ "$rc" -eq 0 ] && [ -s "${3%.mp3}.part.mp3" ]
  }
  attempt=1
  while [ "$attempt" -le "$RETRY" ]; do
    rm -f "${3%.mp3}.part.mp3"
    if attempt_tts "$1" "$2" "$3" && mv "${3%.mp3}.part.mp3" "$3"; then
      echo "OK   $3"
      exit 0
    fi
    rm -f "${3%.mp3}.part.mp3"
    attempt=$((attempt + 1))
    [ "$attempt" -le "$RETRY" ] && sleep 2
  done
  echo "FAIL $3"
  # .errors.log is truncated at the start of every run, so its content always
  # reflects the current/final state, not failures that were already fixed.
  echo "$3" >> "$OUT_DEFAULT/.errors.log"
  echo "$3" >> "$TTS_FAILS"
'
export TTS_WORKER VOICE RETRY OUT_DEFAULT SCRIPT_DIR TTS_TIMEOUT

# ---- Main loop: resume-safe + worker pool ------------------------------------
SKIPPED=0
GENERATED=0

# clear .part leftovers from any earlier interrupted run
find "$OUT_DEFAULT" -type f -name '*.part.mp3' -delete

# start a fresh failure log: entries that were fixed on a later run disappear,
# so the log always reflects only unresolved failures
: > "$OUT_DEFAULT/.errors.log"

export TTS_FAILS

while IFS= read -r job_text \
   && IFS= read -r job_dir \
   && IFS= read -r job_file; do
  # Resume support: skip verses that already have a non-empty mp3.
  if [ -s "$job_file" ]; then
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  rm -f "$job_file"   # regenerate zero-byte leftovers from killed runs

  # LIMIT: smoke-testing only
  if [ "$LIMIT" -gt 0 ] 2>/dev/null && [ "$GENERATED" -ge "$LIMIT" ]; then
    echo "LIMIT=$LIMIT reached, stopping (run again to continue)."
    break
  fi

  # Cap the number of concurrent jobs at WORKERS.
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
