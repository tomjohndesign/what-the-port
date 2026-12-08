#!/bin/bash
# Run WhatThePort's Swift tests on both full Xcode and Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

EXTRA_FLAGS=()
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
if [[ -d "${CLT_FRAMEWORKS}/Testing.framework" ]]; then
    EXTRA_FLAGS+=(
        -Xswiftc -F -Xswiftc "${CLT_FRAMEWORKS}"
        -Xlinker -rpath -Xlinker "${CLT_FRAMEWORKS}"
        -Xlinker -rpath -Xlinker "${CLT_LIB}"
    )
fi

exec swift test --jobs 4 ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$@"
