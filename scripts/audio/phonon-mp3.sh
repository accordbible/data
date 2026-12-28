# phonon-mp3.sh — synthesise text with Ollama's phonon:40m-en speech model and
# convert the result to MP3 with ffmpeg.
#
# Voices are free-form names resolved by the model, not IDs. List every voice
# the model knows with:
#
#   ollama show phonon:40m-en
#
# They come from Gradium's catalogue, grouped by accent:
#   https://huggingface.co/gradium/phonon-voices
#
# English male voices:
#   American (en-US): Easton, Micah, Miles, Preston, Russell, Trevor
#   British  (en-GB): Edwin, Hugh, Alfie, Spencer, Toby, Teddy
#
# The default voice is Easton — American English, male. Override it for a single
# call with the third argument, or globally with VOICE (build_audio.sh passes
# VOICE through, defaulting it to Easton too). The British audio set was made
# with Edwin; the American set uses Easton.

phonon-mp3() {
  local DEFAULT_VOICE="Easton"         # ← change this to whatever you like (or "default")
  local text="${1:?Usage: phonon-mp3 \"text\" [output.mp3] [voice]}"
  local output="${2:-speech.mp3}"
  local voice="${3:-$DEFAULT_VOICE}"
  local tmp="/tmp/phonon-$$.wav"

  ollama run phonon:40m-en --voice "$voice" "$text" > "$tmp" && \
  ffmpeg -i "$tmp" -codec:a libmp3lame -qscale:a 2 "$output" -y && \
  rm -f "$tmp" && \
  echo "Wrote $output (voice: $voice)"
}
