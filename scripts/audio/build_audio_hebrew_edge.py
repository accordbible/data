#!/usr/bin/env python3
"""Generate resumable Hebrew MP3 Bible audio using edge-tts."""

import sys

from _edge_tts_common import run_cli

DEFAULT_VOICE = "he-IL-AvriNeural"
VOICE_EXAMPLES = "he-IL-AvriNeural, he-IL-HilaNeural"

if __name__ == "__main__":
    sys.exit(run_cli(DEFAULT_VOICE, "Hebrew", VOICE_EXAMPLES))
