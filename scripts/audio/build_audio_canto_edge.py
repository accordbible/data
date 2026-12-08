#!/usr/bin/env python3
"""Generate resumable Cantonese MP3 Bible audio using edge-tts."""

import sys

from _edge_tts_common import run_cli

DEFAULT_VOICE = "zh-HK-HiuGaaiNeural"
VOICE_EXAMPLES = "zh-HK-HiuGaaiNeural, zh-HK-HiuMaanNeural, zh-HK-WanLungNeural"

if __name__ == "__main__":
    sys.exit(run_cli(DEFAULT_VOICE, "Cantonese", VOICE_EXAMPLES))
