#!/usr/bin/env python3
"""Generate resumable Hebrew MP3 Bible audio using edge-tts."""

import re
import sys
import unicodedata

from _edge_tts_common import run_cli

DEFAULT_VOICE = "he-IL-AvriNeural"
VOICE_EXAMPLES = "he-IL-AvriNeural, he-IL-HilaNeural"

# Cantillation marks (U+0591..U+05AF); keep niqqud vowels & shin/sin dots intact.
_CANTILLATION_RE = re.compile(r"[֑-֯]")


def hebrew_fallback(text: str) -> str:
    """Progressive fallback on edge-tts rejection: first NFKC-normalize Hebrew
    presentation forms (U+FB2A/FB2B etc., which edge-tts sometimes refuses with
    "No audio was received"), then strip cantillation marks."""
    alt = unicodedata.normalize("NFKC", text).strip()
    if alt != text:
        return alt
    return _CANTILLATION_RE.sub("", text).strip()


if __name__ == "__main__":
    sys.exit(
        run_cli(
            DEFAULT_VOICE,
            "Hebrew",
            VOICE_EXAMPLES,
            get_transforms=lambda _args: (None, hebrew_fallback),
        )
    )
