#!/bin/bash
# Package the app as the website's disk image: the app beside an Applications
# shortcut on the background in dmg/. Signs the image when CODE_SIGN_IDENTITY
# is a real identity; release.sh notarizes it.
set -euo pipefail
cd "$(dirname "$0")"

PREPARE_ONLY=0
if [[ "${1:-}" == "--prepare-only" ]]; then
    PREPARE_ONLY=1
    shift
fi

APP="${1:-.build/WhatThePort.app}"
DMG="${2:-.build/WhatThePort.dmg}"
if [[ "${PREPARE_ONLY}" -eq 0 && ! -d "${APP}" ]]; then
    echo "Usage: $0 [--prepare-only] [app] [output.dmg] (build the app with ./build-app.sh first)" >&2
    exit 1
fi

# dmgbuild writes the Finder layout (.DS_Store) directly, so no Finder
# scripting or GUI session is needed. Dependencies are hash-pinned and
# installed without pulling unverified transitive packages.
VENV=".build/dmgbuild"
REQ="dmg/requirements.txt"
REQ_STAMP="${VENV}/.requirements-sha256"
REQ_HASH="$(shasum -a 256 "${REQ}" | awk '{ print $1 }')"
if [[ ! -x "${VENV}/bin/dmgbuild" || ! -f "${REQ_STAMP}" || "$(cat "${REQ_STAMP}")" != "${REQ_HASH}" ]]; then
    rm -rf "${VENV}"
    python3 -m venv "${VENV}"
    "${VENV}/bin/pip" install --quiet --disable-pip-version-check --require-hashes --no-deps -r "${REQ}"
    printf '%s\n' "${REQ_HASH}" > "${REQ_STAMP}"
fi

if [[ "${PREPARE_ONLY}" -eq 1 ]]; then
    echo "Prepared ${VENV}/bin/dmgbuild"
    exit 0
fi

rm -f "${DMG}"
"${VENV}/bin/dmgbuild" -s dmg/settings.py -D app="${APP}" WhatThePort "${DMG}"

IDENTITY="${CODE_SIGN_IDENTITY:--}"
if [[ "${IDENTITY}" != "-" ]]; then
    codesign --force --sign "${IDENTITY}" --timestamp "${DMG}"
    codesign --verify --strict "${DMG}"
fi
hdiutil verify -quiet "${DMG}"
echo "Built ${DMG}"
