#!/bin/bash
# Run WhatThePort's Swift tests on both full Xcode and Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

DEVELOPER_DIR_ACTIVE="$(xcode-select -p 2>/dev/null || true)"
EXTRA_FLAGS=()
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
# Only pass Command Line Tools Testing.framework paths when CLT is the active
# developer directory; never mix CLT frameworks into a full Xcode toolchain.
if [[ "${DEVELOPER_DIR_ACTIVE}" == "/Library/Developer/CommandLineTools"* && -d "${CLT_FRAMEWORKS}/Testing.framework" ]]; then
    EXTRA_FLAGS+=(
        -Xswiftc -F -Xswiftc "${CLT_FRAMEWORKS}"
        -Xlinker -rpath -Xlinker "${CLT_FRAMEWORKS}"
        -Xlinker -rpath -Xlinker "${CLT_LIB}"
    )
fi

# Run serially by default so tests that spawn subprocesses or wait on sockets
# never starve Swift Concurrency's cooperative thread pool on 3-core CI runners.
PARALLEL_FLAGS=(--no-parallel)
for arg in "$@"; do
    if [[ "$arg" == "--parallel" || "$arg" == "--no-parallel" ]]; then
        PARALLEL_FLAGS=()
        break
    fi
done

exec swift test --jobs 4 ${PARALLEL_FLAGS[@]+"${PARALLEL_FLAGS[@]}"} ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$@"
