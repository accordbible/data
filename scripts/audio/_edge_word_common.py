#!/usr/bin/env python3
"""Shared edge-tts runner for word-level and lexeme-level MP3 Bible audio.

Reads `Word` and `Lexeme` from the `morphology` table in:
  $HOME/accordbible/data/morphology.sqlite

Output structure matches $HOME/accordbible/data/audio/bibles/BHS5:
  <output_root>/<bible_name>/default/<book>_<chapter>/<bible_name>_<book>_<chapter>_<verse>_<word_id>.mp3
  <output_root>/<bible_name>/default/<book>_<chapter>/lex_<bible_name>_<book>_<chapter>_<verse>_<word_id>.mp3

Unique words/lexemes are synthesized once into a voice-specific disk cache
(.word_cache_edge/<voice>_<rate>/) and copied to target paths. All writes go
to .tmp files and are atomically renamed via os.replace().
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import os
import random
import shutil
import sqlite3
import sys
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor, as_completed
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

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_DB = Path.home() / "accordbible" / "data" / "morphology.sqlite"
DEFAULT_OUTPUT_ROOT = Path.home() / "accordbible" / "data" / "audio" / "bibles"
DEFAULT_CACHE_DIR = SCRIPT_DIR / ".word_cache_edge"


def text_hash(text: str) -> str:
    """Stable short hash for cache filenames."""
    return hashlib.sha1(text.encode("utf-8")).hexdigest()


async def synthesize_cached(
    sem: asyncio.Semaphore,
    cache_path_str: str,
    text: str,
    voice: str,
    rate: str,
    retries: int,
    fallback_transforms: tuple[Callable[[str], str], ...] = (),
) -> tuple[str, bool, str]:
    """Synthesize a unique word/lexeme into the cache directory with retries."""
    cache_path = Path(cache_path_str)
    if cache_path.exists() and cache_path.stat().st_size > 0:
        return (cache_path_str, True, "skipped")

    cache_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cache_path.with_name(cache_path.name + ".tmp")

    last_err = ""
    current_text = text
    for attempt in range(1, retries + 1):
        try:
            async with sem:
                comm = edge_tts.Communicate(current_text, voice=voice, rate=rate)
                await comm.save(str(tmp_path))
            if tmp_path.exists() and tmp_path.stat().st_size > 0:
                os.replace(tmp_path, cache_path)
                return (cache_path_str, True, "generated")
            last_err = "edge-tts produced empty file"
        except edge_tts.exceptions.NoAudioReceived as exc:
            last_err = str(exc)
            switched = False
            for fn in fallback_transforms:
                alt = fn(current_text)
                if alt and alt != current_text:
                    current_text = alt
                    switched = True
                    break
            if switched:
                continue
        except Exception as exc:
            last_err = str(exc)
        finally:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)

        if attempt < retries:
            delay = min(30.0, 2.0**attempt) + random.uniform(0.5, 1.5)
            await asyncio.sleep(delay)

    return (cache_path_str, False, last_err or "unknown error")


def _copy_to_target(task: tuple[str, str, bool]) -> tuple[str, bool, str]:
    """Copy cached MP3 to target path atomically."""
    cache_path_str, out_path_str, overwrite = task
    out_path = Path(out_path_str)
    if not overwrite and out_path.exists() and out_path.stat().st_size > 0:
        return (out_path_str, True, "skipped")

    cache_path = Path(cache_path_str)
    if not cache_path.exists() or cache_path.stat().st_size == 0:
        return (out_path_str, False, f"missing cache file: {cache_path}")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_name(out_path.name + ".tmp")
    try:
        shutil.copyfile(cache_path, tmp_path)
        os.replace(tmp_path, out_path)
        return (out_path_str, True, "copied")
    except Exception as exc:
        tmp_path.unlink(missing_ok=True)
        return (out_path_str, False, str(exc))


def collect_tasks(
    db_path: Path,
    bible_name: str | None,
    output_root: Path,
    voice_cache_dir: Path,
    start_book: int,
    end_book: int,
    overwrite: bool,
    text_transform: Callable[[str], str] | None = None,
    limit: int | None = None,
    source_to_bible: dict[str, str] | None = None,
    only_source: str | None = None,
) -> tuple[list[tuple[str, str]], list[tuple[str, str, bool]], int]:
    """Scan morphology rows and return (unique_synth_tasks, copy_tasks, skipped_count)."""
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    cur = conn.cursor()
    if source_to_bible is not None:
        query = (
            "SELECT WordID, Book, Chapter, Verse, Word, Lexeme, Source "
            "FROM morphology WHERE Book >= ? AND Book <= ?"
        )
        params: list[object] = [start_book, end_book]
        if only_source is not None:
            query += " AND Source = ?"
            params.append(only_source)
        query += " ORDER BY WordID"
        cur.execute(query, params)
    else:
        cur.execute(
            "SELECT WordID, Book, Chapter, Verse, Word, Lexeme "
            "FROM morphology "
            "WHERE Book >= ? AND Book <= ? "
            "ORDER BY WordID",
            (start_book, end_book),
        )

    unique_texts: dict[str, str] = {}
    copy_tasks: list[tuple[str, str, bool]] = []
    skipped = 0
    rows_matched = 0

    for row in cur:
        if source_to_bible is not None:
            word_id, book, chapter, verse, word, lexeme, source = row
            row_bible = source_to_bible.get(source)
            if row_bible is None:
                continue
        else:
            word_id, book, chapter, verse, word, lexeme = row
            row_bible = bible_name
            assert row_bible is not None

        chapter_dir = output_root / row_bible / "default" / f"{book}_{chapter}"
        entries = [
            (word, chapter_dir / f"{row_bible}_{book}_{chapter}_{verse}_{word_id}.mp3"),
            (lexeme, chapter_dir / f"lex_{row_bible}_{book}_{chapter}_{verse}_{word_id}.mp3"),
        ]

        row_added = False
        for raw_text, out_path in entries:
            if not overwrite and out_path.exists() and out_path.stat().st_size > 0:
                skipped += 1
                continue
            if not raw_text:
                continue
            text = (
                text_transform(str(raw_text))
                if text_transform is not None
                else str(raw_text).strip()
            )
            if not text:
                continue

            h = text_hash(text)
            cache_path = voice_cache_dir / h[:2] / f"{h}.mp3"
            cache_str = str(cache_path)

            if not (cache_path.exists() and cache_path.stat().st_size > 0):
                unique_texts[cache_str] = text

            copy_tasks.append((cache_str, str(out_path), overwrite))
            row_added = True

        if row_added:
            rows_matched += 1
            if limit is not None and rows_matched >= limit:
                break

    conn.close()
    return list(unique_texts.items()), copy_tasks, skipped


async def run_async(
    args: argparse.Namespace,
    bible_name: str | None,
    text_transform: Callable[[str], str] | None = None,
    fallback_transforms: tuple[Callable[[str], str], ...] = (),
    source_to_bible: dict[str, str] | None = None,
) -> int:
    """Synthesize unique words/lexemes into cache, then copy to target paths."""
    if not args.db.exists():
        print(f"Error: SQLite DB not found: {args.db}", file=sys.stderr)
        return 1

    rate_slug = args.rate.replace("%", "pct").replace("+", "plus").replace("-", "minus")
    voice_cache_dir = args.cache_dir / f"{args.voice}_{rate_slug}"
    only_source = getattr(args, "only", None)
    target_label = (
        ", ".join(source_to_bible.values())
        if source_to_bible is not None
        else str(bible_name)
    )

    t0 = time.monotonic()
    print(f"Target: {target_label} (books {args.start_book}..{args.end_book})", flush=True)
    print(f"Voice: {args.voice} (rate={args.rate})", flush=True)
    print("Scanning morphology database and existing audio files...", flush=True)
    synth_tasks, copy_tasks, skipped = collect_tasks(
        args.db,
        bible_name,
        args.output_root,
        voice_cache_dir,
        args.start_book,
        args.end_book,
        overwrite=args.overwrite,
        text_transform=text_transform,
        limit=args.limit,
        source_to_bible=source_to_bible,
        only_source=only_source,
    )
    print(f"Scan finished in {time.monotonic() - t0:.1f}s")
    print(f"Existing targets (skipped): {skipped}")
    print(f"Pending target files: {len(copy_tasks)}")
    print(f"Unique words/lexemes to synthesize: {len(synth_tasks)}")

    if args.dry_run or (not synth_tasks and not copy_tasks):
        return 0

    failed = 0

    if synth_tasks:
        t1 = time.monotonic()
        total_s = len(synth_tasks)
        gen_s = 0
        sem = asyncio.Semaphore(max(1, args.concurrency))
        tasks = [
            asyncio.create_task(
                synthesize_cached(
                    sem,
                    cache_str,
                    text,
                    args.voice,
                    args.rate,
                    args.retries,
                    fallback_transforms=fallback_transforms,
                )
            )
            for cache_str, text in synth_tasks
        ]
        for idx, coro in enumerate(asyncio.as_completed(tasks), 1):
            cache_str, ok, status = await coro
            if ok:
                if status == "generated":
                    gen_s += 1
            else:
                failed += 1
                print(f"SYNTH FAILED {cache_str}: {status}", file=sys.stderr)

            if idx % 200 == 0 or idx == total_s:
                el = time.monotonic() - t1
                r = idx / el if el > 0 else 0.0
                eta = (total_s - idx) / r if r > 0 else 0.0
                print(
                    f"[synth {idx}/{total_s}] generated={gen_s} failed={failed} "
                    f"rate={r:.1f}/s eta={eta/60:.1f}m",
                    flush=True,
                )

    if copy_tasks:
        t2 = time.monotonic()
        total_c = len(copy_tasks)
        copied = 0
        copy_failed = 0
        workers = max(4, min(32, (os.cpu_count() or 4) * 2))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = [pool.submit(_copy_to_target, t) for t in copy_tasks]
            for idx, fut in enumerate(as_completed(futures), 1):
                out_str, ok, status = fut.result()
                if ok:
                    if status == "copied":
                        copied += 1
                else:
                    copy_failed += 1
                    print(f"COPY FAILED {out_str}: {status}", file=sys.stderr)

                if idx % 10000 == 0 or idx == total_c:
                    el = time.monotonic() - t2
                    r = idx / el if el > 0 else 0.0
                    print(
                        f"[copy {idx}/{total_c}] copied={copied} failed={copy_failed} rate={r:.0f}/s",
                        flush=True,
                    )
        failed += copy_failed

    return 2 if failed else 0


def run_cli(
    bible_name: str | None,
    default_book_range: tuple[int, int],
    default_voice: str,
    language: str,
    voice_examples: str,
    default_db: Path = DEFAULT_DB,
    source_to_bible: dict[str, str] | None = None,
    add_extra_args: Callable[[argparse.ArgumentParser], None] | None = None,
    get_transforms: Callable[
        [argparse.Namespace],
        tuple[Callable[[str], str] | None, tuple[Callable[[str], str], ...]],
    ]
    | None = None,
) -> int:
    """Parse CLI arguments and run the word-level edge-tts pipeline."""
    target_desc = (
        "/".join(source_to_bible.values())
        if source_to_bible is not None
        else str(bible_name)
    )
    parser = argparse.ArgumentParser(
        description=f"Generate resumable {language} word & lexeme MP3 audio ({target_desc}) using edge-tts."
    )
    parser.add_argument(
        "start_book",
        nargs="?",
        type=int,
        default=default_book_range[0],
        help=f"Start book number (inclusive; default: {default_book_range[0]})",
    )
    parser.add_argument(
        "end_book",
        nargs="?",
        type=int,
        default=default_book_range[1],
        help=f"End book number (inclusive; default: {default_book_range[1]})",
    )
    parser.add_argument("--db", type=Path, default=default_db, help=f"Path to morphology SQLite DB (default: {default_db}).")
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
        "--output-root",
        type=Path,
        default=DEFAULT_OUTPUT_ROOT,
        help=f"Base output directory (default: {DEFAULT_OUTPUT_ROOT}).",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=DEFAULT_CACHE_DIR,
        help=f"Unique-word MP3 cache dir (default: {DEFAULT_CACHE_DIR}).",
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
        help="Max retry attempts per word on transient errors (default: 5).",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Overwrite existing non-empty target .mp3 files.",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=None,
        help="Process at most N morphology rows (useful for testing).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Count existing, pending targets, and unique TTS syntheses without writing files.",
    )
    if add_extra_args is not None:
        add_extra_args(parser)
    args = parser.parse_args()
    text_transform, fallback_transforms = (
        get_transforms(args) if get_transforms is not None else (None, ())
    )
    return asyncio.run(
        run_async(
            args,
            bible_name,
            text_transform=text_transform,
            fallback_transforms=fallback_transforms,
            source_to_bible=source_to_bible,
        )
    )
