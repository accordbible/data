#!/usr/bin/env python3
"""Generate resumable Greek MP3 Bible audio using edge-tts.

Includes polytonic-to-monotonic Greek normalization (enabled by default, disable
with --no-normalize) so raw polytonic/Oxia characters do not cause edge-tts to
spell words letter-by-letter or return NoAudioReceived.
"""

import argparse
import sys
import unicodedata

from _edge_tts_common import run_cli

DEFAULT_VOICE = "el-GR-NestorasNeural"
VOICE_EXAMPLES = "el-GR-NestorasNeural, el-GR-AthinaNeural"


def polytonic_to_monotonic(text: str) -> str:
    """Normalize polytonic Greek text to monotonic Greek for edge-tts.

    - Maps grave (\u0300) and perispomeni/circumflex (\u0342) to acute/tonos (\u0301).
    - Keeps acute (\u0301) and diaeresis (\u0308).
    - Strips breathings (\u0313, \u0314), iota subscript (\u0345), macron/breve, etc.
    """
    nfd = unicodedata.normalize("NFD", text)
    out: list[str] = []
    for ch in nfd:
        if ch in ("\u0300", "\u0342"):
            out.append("\u0301")
        elif ch in ("\u0301", "\u0308") or not unicodedata.combining(ch):
            out.append(ch)
    return unicodedata.normalize("NFC", "".join(out)).strip()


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
        polytonic_to_monotonic,
    )


if __name__ == "__main__":
    sys.exit(
        run_cli(
            DEFAULT_VOICE,
            "Greek",
            VOICE_EXAMPLES,
            add_extra_args=_add_args,
            get_transforms=_get_transforms,
        )
    )
