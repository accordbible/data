#!/usr/bin/env python3
"""Shared edge-tts batch runner for verse-by-verse MP3 Bible audio.

Output layout matches /home/eliran/accordbible/data/audio/bibles/NET:
  <output_root>/<BIBLE>/default/<book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3

Resume / atomic-write guarantees:
  - Existing non-empty .mp3 files are skipped unless --overwrite is passed.
  - Audio is written to a temporary .mp3.tmp file and atomically renamed via
    os.replace() only after edge-tts produces a non-empty file.
"""

from __future__ import annotations

import argparse
import asyncio
import html
import os
import random
import re
import sqlite3
import sys
import time
from collections.abc import Callable
from pathlib import Path

try:
    import edge_tts
except ModuleNotFoundError:
    for _candidate in (
        Path(__file__).resolve().parent / ".venv" / "bin" / "python3",
        Path.home() / "ai" / "bin" / "python3",
    ):
        if _candidate.exists() and Path(sys.executable) != _candidate:
            os.execv(str(_candidate), [str(_candidate), *sys.argv])
    raise

DEFAULT_BIBLES_DIR = Path.home() / "accordbible" / "data" / "bibles"
DEFAULT_CSV_DIR = Path.home() / "dev" / "LXX-Rahlfs-1935" / "19_LXX_audio"
DEFAULT_OUTPUT_ROOT = Path.home() / "accordbible" / "data" / "audio" / "bibles"

_TAG_RE = re.compile(r"<[^>]*>")
_BRACE_RE = re.compile(r"[{}]")
_LEAD_DASH_NUM_RE = re.compile(r"^-+\s*[0-9][0-9.,]*\s*")
_LEAD_DASH_ONLY_RE = re.compile(r"^-+$")
_LEAD_SPACE_DASH_RE = re.compile(r"^[\s-]+")
_MULTI_SPACE_RE = re.compile(r" +")


def clean_verse_text(raw: str) -> str:
    """Strip HTML tags, {...} marks, entities, and leading dash-number artifacts."""
    text = raw.replace("\r", " ").replace("\n", " ").replace("\t", " ")
    text = _TAG_RE.sub("", text)
    text = _BRACE_RE.sub("", text)
    text = html.unescape(text)
    text = _LEAD_DASH_NUM_RE.sub("", text)
    text = _LEAD_DASH_ONLY_RE.sub("", text)
    text = _LEAD_SPACE_DASH_RE.sub("", text)
    text = _MULTI_SPACE_RE.sub(" ", text).strip()
    return text


def load_verses(
    bible: str,
    bibles_dir: Path,
    csv_dir: Path,
    start_book: int,
    end_book: int,
) -> tuple[list[tuple[int, int, int, str]], str]:
    """Load (book, chapter, verse, cleaned_text) rows from .bible SQLite or CSV."""
    db_file = bibles_dir / f"{bible}.bible"
    csv_file = csv_dir / f"{bible}.csv"

    rows: list[tuple[int, int, int, str]] = []
    if db_file.is_file():
        conn = sqlite3.connect(f"file:{db_file}?mode=ro", uri=True)
        try:
            cur = conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('VersesPlain','Verses')"
            )
            tables = {r[0] for r in cur.fetchall()}
            if tables:
                table = "VersesPlain" if "VersesPlain" in tables else "Verses"
                q = (
                    f"SELECT Book, Chapter, Verse, Scripture FROM {table} "
                    "WHERE Book > 0 AND Book >= ? AND Book <= ? "
                    "ORDER BY Book, Chapter, Verse"
                )
                for book, ch, vs, scripture in conn.execute(q, (start_book, end_book)):
                    if not scripture:
                        continue
                    cleaned = clean_verse_text(str(scripture))
                    if cleaned:
                        rows.append((int(book), int(ch), int(vs), cleaned))
                return rows, f"{db_file.name} ({table} table)"
        finally:
            conn.close()

    if csv_file.is_file():
        with csv_file.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.rstrip("\r\n")
                if not line:
                    continue
                parts = line.split("\t")
                if len(parts) < 4:
                    continue
                try:
                    book, ch, vs = int(parts[0]), int(parts[1]), int(parts[2])
                except ValueError:
                    continue
                if book < start_book or book > end_book:
                    continue
                cleaned = clean_verse_text("\t".join(parts[3:]))
                if cleaned:
                    rows.append((book, ch, vs, cleaned))
        return rows, csv_file.name

    raise FileNotFoundError(
        f"Source not found: {db_file} (with VersesPlain/Verses table) or {csv_file}"
    )


async def synthesize_verse(
    sem: asyncio.Semaphore,
    out_path_str: str,
    text: str,
    voice: str,
    rate: str,
    overwrite: bool,
    retries: int,
    fallback_transform: Callable[[str], str] | None = None,
) -> tuple[str, bool, str]:
    """Synthesize one verse with retries and atomic file replacement."""
    out_path = Path(out_path_str)
    if not overwrite and out_path.exists() and out_path.stat().st_size > 0:
        return (out_path_str, True, "skipped")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_name(out_path.name + ".tmp")

    last_err = ""
    current_text = text
    for attempt in range(1, retries + 1):
        try:
            async with sem:
                comm = edge_tts.Communicate(current_text, voice=voice, rate=rate)
                await comm.save(str(tmp_path))
            if tmp_path.exists() and tmp_path.stat().st_size > 0:
                os.replace(tmp_path, out_path)
                return (out_path_str, True, "generated")
            last_err = "edge-tts produced empty file"
        except edge_tts.exceptions.NoAudioReceived as exc:
            last_err = str(exc)
            if fallback_transform is not None:
                alt = fallback_transform(current_text)
                if alt and alt != current_text:
                    current_text = alt
                    continue
        except Exception as exc:
            last_err = str(exc)
        finally:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)

        if attempt < retries:
            delay = min(30.0, 2.0**attempt) + random.uniform(0.5, 1.5)
            await asyncio.sleep(delay)

    return (out_path_str, False, last_err or "unknown error")


def write_readme_once(out_default: Path, bible: str, language: str, voice: str, src_desc: str, total: int) -> None:
    """Create <BIBLE>/default/README.md once if it does not already exist."""
    readme = out_default / "README.md"
    if readme.exists():
        return
    out_default.mkdir(parents=True, exist_ok=True)
    readme.write_text(
        f"# MP3 Audio Bible - {bible}, {language} voice (edge-tts: {voice})\n\n"
        f"MP3 audio bible, verse by verse, generated from the bible text ({src_desc}, "
        f"{total} verses in scope) using Microsoft Edge TTS (`edge-tts`, voice `{voice}`).\n\n"
        "Structure: <book>_<chapter>/<BIBLE>_<book>_<chapter>_<verse>.mp3\n",
        encoding="utf-8",
    )


async def run_async(
    args: argparse.Namespace,
    language: str,
    text_transform: Callable[[str], str] | None = None,
    fallback_transform: Callable[[str], str] | None = None,
) -> int:
    """Collect pending verses and synthesize them concurrently."""
    rows, src_desc = load_verses(
        args.bible,
        args.bibles_dir,
        args.csv_dir,
        args.start_book,
        args.end_book,
    )
    out_default = args.output_root / args.bible / "default"
    write_readme_once(out_default, args.bible, language, args.voice, src_desc, len(rows))

    pending: list[tuple[str, str]] = []
    skipped = 0
    for book, ch, vs, text in rows:
        if text_transform is not None:
            text = text_transform(text)
            if not text:
                continue
        out_path = out_default / f"{book}_{ch}" / f"{args.bible}_{book}_{ch}_{vs}.mp3"
        if not args.overwrite and out_path.exists() and out_path.stat().st_size > 0:
            skipped += 1
            continue
        pending.append((str(out_path), text))
        if args.limit is not None and len(pending) >= args.limit:
            break

    print(f"Bible: {args.bible} ({src_desc})")
    print(f"Voice: {args.voice} (rate={args.rate})")
    print(f"Existing (skipped): {skipped}")
    print(f"Pending to generate: {len(pending)}")

    if args.dry_run or not pending:
        return 0

    sem = asyncio.Semaphore(max(1, args.concurrency))
    start = time.monotonic()
    generated = 0
    failed = 0
    total = len(pending)
    errors_log = out_default / ".errors.log"
    failed_paths: list[str] = []

    tasks = [
        asyncio.create_task(
            synthesize_verse(
                sem,
                out_path,
                text,
                args.voice,
                args.rate,
                args.overwrite,
                args.retries,
                fallback_transform=fallback_transform,
            )
        )
        for out_path, text in pending
    ]

    for idx, coro in enumerate(asyncio.as_completed(tasks), 1):
        out_path, ok, status = await coro
        if ok:
            if status == "generated":
                generated += 1
        else:
            failed += 1
            failed_paths.append(out_path)
            print(f"FAILED {out_path}: {status}", file=sys.stderr)

        if idx % 100 == 0 or idx == total:
            elapsed = time.monotonic() - start
            rate_s = idx / elapsed if elapsed > 0 else 0.0
            eta_sec = (total - idx) / rate_s if rate_s > 0 else 0.0
            print(
                f"[{idx}/{total}] generated={generated} failed={failed} "
                f"rate={rate_s:.1f}/s eta={eta_sec/60:.1f}m",
                flush=True,
            )

    errors_log.write_text(
        "\n".join(failed_paths) + ("\n" if failed_paths else ""), encoding="utf-8"
    )
    return 2 if failed else 0


def run_cli(
    default_voice: str,
    language: str,
    voice_examples: str,
    add_extra_args: Callable[[argparse.ArgumentParser], None] | None = None,
    get_transforms: Callable[
        [argparse.Namespace],
        tuple[Callable[[str], str] | None, Callable[[str], str] | None],
    ]
    | None = None,
) -> int:
    """Parse CLI arguments and run the edge-tts pipeline."""
    parser = argparse.ArgumentParser(
        description=f"Generate resumable {language} Bible MP3 audio using edge-tts."
    )
    parser.add_argument("bible", help="Bible name (e.g. CUV)")
    parser.add_argument("start_book", nargs="?", type=int, default=0, help="Start book number (inclusive)")
    parser.add_argument("end_book", nargs="?", type=int, default=999999, help="End book number (inclusive)")
    parser.add_argument(
        "--voice",
        default=default_voice,
        help=f"edge-tts voice ({voice_examples}; default: {default_voice})",
    )
    parser.add_argument(
        "--rate",
        default="+0%",
        help="Speech rate adjustment (e.g. -10%%, +0%%, +10%%; default: +0%%).",
    )
    parser.add_argument(
        "--bibles-dir",
        type=Path,
        default=DEFAULT_BIBLES_DIR,
        help=f"Directory containing <BIBLE>.bible (default: {DEFAULT_BIBLES_DIR})",
    )
    parser.add_argument(
        "--csv-dir",
        type=Path,
        default=DEFAULT_CSV_DIR,
        help=f"Fallback directory containing <BIBLE>.csv (default: {DEFAULT_CSV_DIR})",
    )
    parser.add_argument(
        "--output-root",
        type=Path,
        default=DEFAULT_OUTPUT_ROOT,
        help=f"Base output directory (default: {DEFAULT_OUTPUT_ROOT})",
    )
    parser.add_argument(
        "--concurrency",
        type=int,
        default=3,
        help="Max concurrent edge-tts requests (default: 3).",
    )
    parser.add_argument(
        "--retries",
        type=int,
        default=5,
        help="Max retry attempts per verse on transient errors (default: 5).",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Overwrite existing non-empty .mp3 files.",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=None,
        help="Generate at most N verses (useful for testing).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Count existing vs. pending files without generating audio.",
    )
    if add_extra_args is not None:
        add_extra_args(parser)
    args = parser.parse_args()
    text_transform, fallback_transform = (
        get_transforms(args) if get_transforms is not None else (None, None)
    )
    try:
        return asyncio.run(
            run_async(
                args,
                language,
                text_transform=text_transform,
                fallback_transform=fallback_transform,
            )
        )
    except FileNotFoundError as exc:
        print(exc, file=sys.stderr)
        return 1
