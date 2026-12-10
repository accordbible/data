#!/usr/bin/env bash
#
# package_audio.sh — zip a generated verse-by-verse MP3 audio tree into per-book
# archives under GitHub's file-size limit, matching the layout of the
# MP3-<Accent>-<BIBLE> repos (e.g. MP3-BritishAccent-KJV):
#
#   NN_<BookName>.zip                    one book that fits a single archive
#   NN_<BookName>_<startCh>-<endCh>.zip  a long book split by chapter range
#
# NN is the zero-padded canonical book number (01–66); BookName follows the
# British set's spelling (`09_1Samuel`, `22_Song_of_Songs`, `44_Acts_of_Apostles`).
#
# The split point is size-driven: chapters are added to an archive until the
# next one would push it past MAX_BYTES, then a new range starts. Each archive
# is verified to be under HARD_LIMIT (GitHub rejects files >= 100 MB).
#
# Usage:
#   ./package_audio.sh BIBLE [--out DIR] [--max-bytes N] [--audio-root DIR]
#
# Examples:
#   ./package_audio.sh KJV
#   ./package_audio.sh KJV --out ./dist/KJV --max-bytes 95000000
#   AUDIO_ROOT=/tmp/audio_smoke ./package_audio.sh KJV --out /tmp/dist
#
# Environment:
#   AUDIO_ROOT   source tree   (default: $HOME/biblemate/data/audio/bibles)
#   MAX_BYTES    target max uncompressed zip per archive (default 95000000)
#   HARD_LIMIT   refuse to emit anything this size or larger  (default 100000000)
#
# The source for BIBLE is <AUDIO_ROOT>/<BIBLE>/default/<book>_<chapter>/*.mp3,
# the layout build_audio.sh writes. Only that BIBLE is packaged; other voices
# (e.g. KJV/hfc) sitting next to `default` are ignored.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

AUDIO_ROOT="${AUDIO_ROOT:-$HOME/biblemate/data/audio/bibles}"
MAX_BYTES="${MAX_BYTES:-95000000}"
HARD_LIMIT="${HARD_LIMIT:-100000000}"
OUT_DIR=""

usage() { sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }

BIBLE="${1:-}"
[ -n "$BIBLE" ] || usage 1
shift || true

while [ $# -gt 0 ]; do
  case "$1" in
    --out)        OUT_DIR="${2:?--out needs a dir}"; shift 2 ;;
    --max-bytes)  MAX_BYTES="${2:?--max-bytes needs a number}"; shift 2 ;;
    --audio-root) AUDIO_ROOT="${2:?--audio-root needs a dir}"; shift 2 ;;
    -h|--help)    usage 0 ;;
    *)            echo "unknown argument: $1" >&2; usage 1 ;;
  esac
done

SRC="$AUDIO_ROOT/$BIBLE/default"
[ -d "$SRC" ] || { echo "source not found: $SRC" >&2; exit 1; }
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../../dist/$BIBLE}"
mkdir -p "$OUT_DIR"

# Canonical book names, 1–66, exactly as the British repos name them.
BOOK_NAMES=(
  "" Genesis Exodus Leviticus Numbers Deuteronomy Joshua Judges Ruth 1Samuel 2Samuel
  1Kings 2Kings 1Chronicles 2Chronicles Ezra Nehemiah Esther Job Psalms Proverbs
  Ecclesiastes Song_of_Songs Isaiah Jeremiah Lamentations Ezekiel Daniel Hosea Joel
  Amos Obadiah Jonah Micah Nahum Habakkuk Zephaniah Haggai Zechariah Malachi
  Matthew Mark Luke John Acts_of_Apostles Romans 1Corinthians 2Corinthians Galatians
  Ephesians Philippians Colossians 1Thessalonians 2Thessalonians 1Timothy 2Timothy
  Titus Philemon Hebrews James 1Peter 2Peter 1John 2John 3John Jude Revelation
)

# Total uncompressed size of a chapter dir (all mp3 + README if present).
chapter_bytes() {
  find "$1" -type f -name '*.mp3' -exec stat -f '%z' {} + 2>/dev/null | awk '{s+=$1} END {print s+0}'
}

# Zip one contiguous chapter range [a..b] of book N into the given archive.
# Stores paths relative to the book dir so extraction yields <book>_<chapter>/.
make_zip() {
  local book="$1" name="$2" a="$3" b="$4" archive="$5"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pkg.XXXXXX")"
  local ch
  for ch in $(seq "$a" "$b"); do
    [ -d "$SRC/${book}_${ch}" ] && cp -R "$SRC/${book}_${ch}" "$tmp/"
  done
  ( cd "$tmp" && zip -r -q -X "$archive" . )
  rm -rf "$tmp"
  local size
  size=$(stat -f '%z' "$archive")
  if [ "$size" -ge "$HARD_LIMIT" ]; then
    echo "ERROR: $archive is $size bytes (>= $HARD_LIMIT); lower MAX_BYTES and re-run" >&2
    exit 1
  fi
  printf '  %-40s %8.1f MB\n' "$(basename "$archive")" "$(echo "$size" | awk '{print $1/1048576}')"
}

made=0
for book in $(seq 1 66); do
  # Chapter dirs for this book, sorted numerically.
  chapters=$(find "$SRC" -maxdepth 1 -type d -name "${book}_*" 2>/dev/null |
    sed "s#.*/${book}_##" | sort -n)
  [ -n "$chapters" ] || continue

  nn=$(printf '%02d' "$book")
  name="${BOOK_NAMES[$book]}"

  # Whole book in one archive?
  total=0
  for ch in $chapters; do total=$((total + $(chapter_bytes "$SRC/${book}_${ch}"))) ; done
  if [ "$total" -lt "$MAX_BYTES" ]; then
    make_zip "$book" "$name" "$(echo "$chapters" | head -1)" "$(echo "$chapters" | tail -1)" \
      "$OUT_DIR/${nn}_${name}.zip"
    made=$((made + 1))
    continue
  fi

  # Split: greedily accumulate chapters until adding one would exceed MAX_BYTES.
  run_start=""
  run_bytes=0
  run_last=""
  flush() {
    [ -n "$run_start" ] || return 0
    make_zip "$book" "$name" "$run_start" "$run_last" \
      "$OUT_DIR/${nn}_${name}_${run_start}-${run_last}.zip"
    made=$((made + 1))
  }
  for ch in $chapters; do
    b=$(chapter_bytes "$SRC/${book}_${ch}")
    if [ -n "$run_start" ] && [ $((run_bytes + b)) -ge "$MAX_BYTES" ]; then
      flush
      run_start="" ; run_bytes=0 ; run_last=""
    fi
    [ -z "$run_start" ] && run_start="$ch"
    run_bytes=$((run_bytes + b))
    run_last="$ch"
  done
  flush
done

echo ""
echo "$BIBLE: packaged $made archive(s) into $OUT_DIR"
over=$(find "$OUT_DIR" -name '*.zip' -size +99M 2>/dev/null | wc -l | tr -d ' ')
if [ "$over" -gt 0 ]; then
  echo "WARNING: $over archive(s) are >= 99 MB; GitHub may reject them" >&2
  exit 2
fi
