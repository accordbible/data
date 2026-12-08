#!/usr/bin/env python3
"""Generate resumable Mandarin MP3 Bible audio using edge-tts."""

import sys

from _edge_tts_common import run_cli

DEFAULT_VOICE = "zh-CN-XiaoxiaoNeural"
VOICE_EXAMPLES = (
    "zh-CN-XiaoxiaoNeural, zh-CN-XiaoyiNeural, zh-CN-YunxiNeural, "
    "zh-CN-YunjianNeural, zh-CN-YunyangNeural"
)

if __name__ == "__main__":
    sys.exit(run_cli(DEFAULT_VOICE, "Mandarin", VOICE_EXAMPLES))
