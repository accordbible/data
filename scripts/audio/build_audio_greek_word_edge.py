#!/usr/bin/env python3
"""Generate resumable Greek word & lexeme MP3 audio (OGNT) using edge-tts.

Reads `Word` and `Lexeme` (books 40..66) from $HOME/accordbible/data/morphology.sqlite
and writes to $HOME/accordbible/data/audio/bibles/OGNT/default/<book>_<chapter>/.
"""

import argparse
import sys

from _edge_word_common import run_cli
from build_audio_greek_edge import polytonic_to_monotonic

BIBLE_NAME = "OGNT"
DEFAULT_BOOK_RANGE = (40, 66)
DEFAULT_VOICE = "el-GR-NestorasNeural"
VOICE_EXAMPLES = "el-GR-NestorasNeural, el-GR-AthinaNeural"

ARCHAIC_GREEK_FALLBACK = str.maketrans({
    "ϛ": "στίγμα",
    "Ϛ": "στίγμα",
    "ϝ": "δίγαμμα",
    "Ϝ": "δίγαμμα",
    "ϟ": "κόππα",
    "Ϟ": "κόππα",
    "ϡ": "σαμπί",
    "Ϡ": "σαμπί",
    "᾿": "",
    "ʹ": "",
    "͵": "",
})


def _archaic_fallback(text: str) -> str:
    return text.translate(ARCHAIC_GREEK_FALLBACK).strip()


def _add_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--no-normalize",
        dest="normalize",
        action="store_false",
        default=True,
        help="Disable polytonic-to-monotonic normalization (not recommended: raw polytonic/Oxia can cause edge-tts to spell words letter-by-letter).",
    )


def _get_transforms(args: argparse.Namespace):
    return (
        polytonic_to_monotonic if args.normalize else None,
        (polytonic_to_monotonic, _archaic_fallback),
    )


if __name__ == "__main__":
    sys.exit(
        run_cli(
            BIBLE_NAME,
            DEFAULT_BOOK_RANGE,
            DEFAULT_VOICE,
            "Greek",
            VOICE_EXAMPLES,
            add_extra_args=_add_args,
            get_transforms=_get_transforms,
        )
    )
