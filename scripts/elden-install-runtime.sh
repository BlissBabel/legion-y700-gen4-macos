#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Bootstrap the packaged updater without Homebrew or Command Line Tools.
set -euo pipefail
archive_dir="$1"
prefix="$2"
runtime="$prefix/python"
probe='import tomllib, compression.zstd, ssl'

# python3 normally links to python3.14 inside the installed tree.
has_local_interpreter() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ -x "$1/bin/python3" ] &&
        [[ "$(/bin/realpath "$1/bin/python3")" == "$(/bin/realpath "$1")/"* ]]
}

# A clean, working runtime can still be reused without unpacking the archive.
if has_local_interpreter "$runtime"; then
    attrs="$(/usr/bin/xattr -rs "$runtime")"
    if [[ "$attrs" != *com.apple.quarantine* ]] && "$runtime/bin/python3" -IB -c "$probe"; then
        exit 0
    fi
fi

mkdir -p "$prefix"
stage="$(mktemp -d "$prefix/.runtime.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

# Check the same private copy we extract, including the archive name in the checksum.
cp "$archive_dir/runtime.tar.gz" "$stage/runtime.tar.gz"
expected="$(cat "$archive_dir/runtime.sha256")"
actual="$(cd "$stage" && /usr/bin/shasum -a 256 runtime.tar.gz)"
if [ "$actual" != "$expected" ]; then
    echo "ERROR: 内置 Python 运行时校验失败" >&2
    exit 1
fi
/usr/bin/tar -xzf "$stage/runtime.tar.gz" -C "$stage"
has_local_interpreter "$stage/python" || {
    echo "ERROR: 运行时缺少 python/bin/python3" >&2
    exit 1
}

# Only repair a matching tree. Compare links without reading their targets.
if has_local_interpreter "$runtime" &&
   /usr/bin/diff -qr --no-dereference "$stage/python" "$runtime" >/dev/null; then
    /usr/bin/xattr -drs com.apple.quarantine "$runtime"
    if "$runtime/bin/python3" -IB -c "$probe"; then exit 0; fi
fi

/usr/bin/xattr -drs com.apple.quarantine "$stage/python"
"$stage/python/bin/python3" -IB -c "$probe"
if [ -e "$runtime" ] || [ -L "$runtime" ]; then
    mv "$runtime" "$stage/previous"
fi
if ! mv "$stage/python" "$runtime"; then
    if [ -e "$stage/previous" ] || [ -L "$stage/previous" ]; then mv "$stage/previous" "$runtime"; fi
    exit 1
fi
