#!/usr/bin/env python3
"""Generate resumable LXX Greek word & lexeme MP3 audio (LXX / LXX-a) using edge-tts.

Reads `Word`, `Lexeme`, and `Source` from $HOME/accordbible/data/morphologyLXX.sqlite:
  - main      -> $HOME/accordbible/data/audio/bibles/LXX/default/<book>_<chapter>/
  - alternate -> $HOME/accordbible/data/audio/bibles/LXX-a/default/<book>_<chapter>/
"""

import argparse
import sys
from pathlib import Path

from _edge_word_common import run_cli
from build_audio_greek_edge import polytonic_to_monotonic
from build_audio_greek_word_edge import _archaic_fallback

DEFAULT_LXX_DB = Path.home() / "accordbible" / "data" / "morphologyLXX.sqlite"
DEFAULT_BOOK_RANGE = (1, 999)
DEFAULT_VOICE = "el-GR-NestorasNeural"
VOICE_EXAMPLES = "el-GR-NestorasNeural, el-GR-AthinaNeural"
SOURCE_TO_BIBLE = {
    "main": "LXX",
    "alternate": "LXX-a",
}


def _add_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--only",
        choices=["main", "alternate"],
        default=None,
        help="Process only 'main' (LXX) or 'alternate' (LXX-a).",
    )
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
            None,
            DEFAULT_BOOK_RANGE,
            DEFAULT_VOICE,
            "LXX Greek",
            VOICE_EXAMPLES,
            default_db=DEFAULT_LXX_DB,
            source_to_bible=SOURCE_TO_BIBLE,
            add_extra_args=_add_args,
            get_transforms=_get_transforms,
        )
    )
