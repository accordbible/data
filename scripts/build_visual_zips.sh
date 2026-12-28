#!/bin/bash
# Build split zip archives for Atlas and Infographics PNG images from
# /Users/admin/biblemate/data into the AccordBible data repo.
#
# Output:
#   accordbible/data/atlas/atlas_{en,sc,tc}.zip.part001, .part002, ...
#   accordbible/data/infographics/infographics_{en,sc,tc}.zip.part001, ...
#
# - Each part is <= 90 MB (GitHub rejects files over 100 MB).
# - The desktop installer reassembles *.zip.partNNN into one zip and
#   extracts its top-level entries into dataDir/<type>/, so each zip
#   contains <lang>/<BBB_CCC_VVV>.png entries (internal/install/github.go,
#   internal/db/visuals.go resolveVisualURL).
#
# Usage: bash build_visual_zips.sh [type] [lang]
#   e.g. bash build_visual_zips.sh atlas en     (single archive)
#        bash build_visual_zips.sh              (all)
#
# Requires ~1 GB free per archive (parts + temporary reassembly check).

set -euo pipefail

SRC_ROOT="${SRC_ROOT:-/Users/admin/biblemate/data}"
REPO="${REPO:-/Users/admin/dev/data/accordbible/data}"
PART_BYTES=$((90 * 1024 * 1024))
MAX_BYTES=$((99 * 1024 * 1024))

build_one() {
	local type="$1" lang="$2"
	local src="$SRC_ROOT/$type/$lang"
	local dest="$REPO/$type"
	local name="${type}_${lang}"
	[ -d "$src" ] || { echo "missing source: $src" >&2; return 1; }
	mkdir -p "$dest"
	rm -f "$dest/${name}.zip.part"*
	local count
	count=$(ls "$src" | grep -c '\.png$')
	local expected
	case "$type" in
		atlas)        expected=164 ;;
		infographics) expected=350 ;;
		*)            expected=0 ;;
	esac
	if [ "$expected" != 0 ] && [ "$count" != "$expected" ]; then
		echo "warning: $src has $count pngs, expected $expected" >&2
	fi

	echo "==> $name ($count pngs)"
	local tmp
	tmp=$(mktemp -d)
	trap 'rm -rf "${tmp:-}"' RETURN

	# Stream the zip straight into fixed-size parts (no large intermediate file,
	# no compression: PNGs are already deflate-compressed).
	(cd "$SRC_ROOT/$type" && zip -q -r0 - "$lang") | split -b "$PART_BYTES" -a 2 - "$tmp/p"

	# Rename p_aa, p_ab, ... -> ${name}.zip.part001, .part002, ...
	local i=1 f suffix
	for f in $(ls "$tmp" | LC_ALL=C sort); do
		suffix=$(printf '%03d' "$i")
		mv "$tmp/$f" "$dest/${name}.zip.part${suffix}"
		i=$((i + 1))
	done

	# Verify: every part under the limit.
	local bad n=0 total=0
	for f in "$dest/${name}".zip.part*; do
		local sz
		sz=$(stat -f%z "$f")
		total=$((total + sz))
		if [ "$sz" -gt "$MAX_BYTES" ]; then bad="$bad $f($sz)"; fi
		n=$((n + 1))
	done
	if [ -n "${bad:-}" ]; then
		echo "ERROR: parts exceed limit:$bad" >&2
		return 1
	fi

	# Verify integrity: reassemble and fully test the archive.
	cat "$dest/${name}".zip.part* > "$tmp/reassembled.zip"
	if ! unzip -t -qq "$tmp/reassembled.zip" > "$tmp/test.log" 2>&1; then
		echo "ERROR: reassembled $name failed 'unzip -t'" >&2
		cat "$tmp/test.log" >&2
		return 1
	fi
	local entries
	entries=$(unzip -l "$tmp/reassembled.zip" | grep -c '\.png$')
	if [ "$entries" != "$count" ]; then
		echo "ERROR: $name zip has $entries pngs, expected $count" >&2
		return 1
	fi
	echo "    OK: $n parts, ${total} bytes total, $entries pngs"
}

main() {
	local types=() langs=(en sc tc)
	if [ $# -ge 1 ]; then types=("$1"); else types=(atlas infographics); fi
	if [ $# -ge 2 ]; then langs=("$2"); fi
	local t l
	for t in "${types[@]}"; do
		for l in "${langs[@]}"; do
			build_one "$t" "$l"
		done
	done
}

main "$@"
