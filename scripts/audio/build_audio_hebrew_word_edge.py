#!/usr/bin/env python3
"""Generate resumable Hebrew word & lexeme MP3 audio (BHS5) using edge-tts.

Reads `Word` and `Lexeme` (books 1..39) from $HOME/accordbible/data/morphology.sqlite
and writes to $HOME/accordbible/data/audio/bibles/BHS5/default/<book>_<chapter>/.
"""

import re
import sys
import unicodedata

from _edge_word_common import run_cli

BIBLE_NAME = "BHS5"
DEFAULT_BOOK_RANGE = (1, 39)
DEFAULT_VOICE = "he-IL-AvriNeural"
VOICE_EXAMPLES = "he-IL-AvriNeural, he-IL-HilaNeural"

# Cantillation marks (U+0591..U+05AF); keep niqqud vowels & shin/sin dots intact.
_CANTILLATION_RE = re.compile(r"[\u0591-\u05AF]")


def nfkc_normalize(text: str) -> str:
    """Fallback: convert Hebrew presentation forms (e.g. U+FB2A/FB2B shin/sin
    with dot) to canonical letter+point sequences. edge-tts rejects some words
    containing presentation forms with "No audio was received"."""
    return unicodedata.normalize("NFKC", text).strip()


def strip_cantillation(text: str) -> str:
    """Fallback: strip Hebrew cantillation marks if edge-tts rejects them."""
    return _CANTILLATION_RE.sub("", text).strip()


if __name__ == "__main__":
    sys.exit(
        run_cli(
            BIBLE_NAME,
            DEFAULT_BOOK_RANGE,
            DEFAULT_VOICE,
            "Hebrew",
            VOICE_EXAMPLES,
            get_transforms=lambda _args: (None, (nfkc_normalize, strip_cantillation)),
        )
    )
