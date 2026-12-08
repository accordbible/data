phonon-mp3() {
  local DEFAULT_VOICE="Edwin"          # ← change this to whatever you like (or "default")
  local text="${1:?Usage: phonon-mp3 \"text\" [output.mp3] [voice]}"
  local output="${2:-speech.mp3}"
  local voice="${3:-$DEFAULT_VOICE}"
  local tmp="/tmp/phonon-$$.wav"

  ollama run phonon:40m-en --voice "$voice" "$text" > "$tmp" && \
  ffmpeg -i "$tmp" -codec:a libmp3lame -qscale:a 2 "$output" -y && \
  rm -f "$tmp" && \
  echo "Wrote $output (voice: $voice)"
}