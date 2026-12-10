#!/bin/bash
# Prepare signed update artifacts locally. Does not publish or deploy anything.
set -euo pipefail
cd "$(dirname "$0")"

if [[ $# -lt 2 || $# -gt 3 || -z "${1:-}" || -z "${2:-}" ]]; then
    echo "Usage: $0 <version> <build-number> [last-urgent-build]" >&2
    exit 1
fi
# Copies older than this build install the release within minutes. It's this
# build for an urgent release, and the last urgent one for an ordinary release.
URGENT_BUILD="${3:-}"
if [[ -n "${URGENT_BUILD}" ]] && ! { [[ "${URGENT_BUILD}" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] && (( 10#${URGENT_BUILD} <= 10#$2 )); }; then
    echo "The last urgent build (${URGENT_BUILD}) must be a build number no higher than $2." >&2
    exit 1
fi
if [[ -z "${CI:-}" && -f update-config.env ]]; then
    source update-config.env
fi
export WTP_VERSION="$1" WTP_BUILD="$2"
export SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-}"
export SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
export CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"
export REQUIRE_UPDATES=--release
python3 scripts/configure-updates.py Info.plist .build/configured-Info.plist

# Notarize with a stored notarytool profile, or with an App Store Connect API key (used in CI).
NOTARY_AUTH=()
if [[ -n "${NOTARYTOOL_PROFILE:-}" ]]; then
    NOTARY_AUTH=(--keychain-profile "${NOTARYTOOL_PROFILE}")
elif [[ -n "${NOTARY_API_KEY_PATH:-}" ]]; then
    if [[ -z "${NOTARY_API_KEY_ID:-}" || -z "${NOTARY_API_ISSUER_ID:-}" ]]; then
        echo "NOTARY_API_KEY_PATH also requires NOTARY_API_KEY_ID and NOTARY_API_ISSUER_ID." >&2
        exit 1
    fi
    NOTARY_AUTH=(--key "${NOTARY_API_KEY_PATH}" --key-id "${NOTARY_API_KEY_ID}" --issuer "${NOTARY_API_ISSUER_ID}")
fi
if [[ ${#NOTARY_AUTH[@]} -gt 0 && "${CODE_SIGN_IDENTITY}" == "-" ]]; then
    echo "Notarization requires CODE_SIGN_IDENTITY to be a Developer ID certificate." >&2
    exit 1
fi
if [[ ${#NOTARY_AUTH[@]} -eq 0 && "${CODE_SIGN_IDENTITY}" != "-" ]]; then
    echo "warning: signing without notarization. Gatekeeper will still block first-time downloads." >&2
fi

# Sparkle reads its private key from the login Keychain unless a key file is given (used in CI).
SPARKLE_KEY=()
if [[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    SPARKLE_KEY=(--ed-key-file "${SPARKLE_PRIVATE_KEY_FILE}")
fi

UPDATES=".build/updates"
ARCHIVE="${UPDATES}/WhatThePort-${WTP_BUILD}.zip"
if [[ -e "${ARCHIVE}" ]]; then
    echo "${ARCHIVE} already exists. Use a new, increasing build number for each release." >&2
    exit 1
fi
# Without one, carry forward the urgent build from the local feed history.
if [[ $# -lt 3 && -f "${UPDATES}/appcast.xml" ]]; then
    URGENT_BUILD="$(python3 scripts/urgent-build.py "${UPDATES}/appcast.xml")"
fi
./build-app.sh --release
TOOLS=".build/artifacts/sparkle/Sparkle/bin"
APP=".build/WhatThePort.app"

notarize() {
    local SUBMISSION SUBMISSION_ID STATUS RC=0
    # Keep stderr separate from stdout so any xcrun/notarytool warnings never corrupt JSON parsing.
    SUBMISSION="$(xcrun notarytool submit "$1" "${NOTARY_AUTH[@]}" --wait --timeout 20m --output-format json)" || RC=$?
    echo "${SUBMISSION}"
    {
        IFS= read -r STATUS || STATUS="Error"
        IFS= read -r SUBMISSION_ID || SUBMISSION_ID=""
    } < <(python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)
    print(s.get("status", "Unknown"))
    print(s.get("id", ""))
except Exception:
    print("Error")
    print("")
' <<< "${SUBMISSION}")
    if [[ ${RC} -ne 0 || "${STATUS}" != "Accepted" ]]; then
        if [[ -n "${SUBMISSION_ID}" ]]; then
            xcrun notarytool log "${SUBMISSION_ID}" "${NOTARY_AUTH[@]}" >&2 || true
        fi
        echo "Notarization of $1 failed (exit=${RC}, status=${STATUS})." >&2
        exit 1
    fi
}

if [[ ${#NOTARY_AUTH[@]} -gt 0 ]]; then
    NOTARIZE_ZIP=".build/notarize.zip"
    rm -f "${NOTARIZE_ZIP}"
    ditto -c -k --sequesterRsrc --keepParent "${APP}" "${NOTARIZE_ZIP}"
    notarize "${NOTARIZE_ZIP}"
    rm -f "${NOTARIZE_ZIP}"
    xcrun stapler staple "${APP}"
    xcrun stapler validate "${APP}"
    spctl --assess --type execute --verbose=2 "${APP}"
fi

# The website download: a disk image with the app beside an Applications shortcut.
./make-dmg.sh "${APP}" .build/WhatThePort.dmg
if [[ ${#NOTARY_AUTH[@]} -gt 0 ]]; then
    notarize .build/WhatThePort.dmg
    xcrun stapler staple .build/WhatThePort.dmg
    xcrun stapler validate .build/WhatThePort.dmg
    spctl --assess --type open --context context:primary-signature --verbose=2 .build/WhatThePort.dmg
fi

STAGING="$(mktemp -d .build/update-staging.XXXXXX)"
trap 'rm -rf "${STAGING}"' EXIT
mkdir -p "${STAGING}/updates"
if [[ -d "${UPDATES}" ]]; then
    ditto "${UPDATES}" "${STAGING}/updates"
fi
STAGED_ARCHIVE="${STAGING}/updates/WhatThePort-${WTP_BUILD}.zip"
ditto -c -k --sequesterRsrc --keepParent "${APP}" "${STAGED_ARCHIVE}"
SIGNATURE="$("${TOOLS}/sign_update" ${SPARKLE_KEY[@]+"${SPARKLE_KEY[@]}"} -p "${STAGED_ARCHIVE}")"
# Check against the key embedded in the app, not just the one that signed.
swift scripts/verify-update-signature.swift "${SPARKLE_PUBLIC_KEY}" "${STAGED_ARCHIVE}" "${SIGNATURE}"
"${TOOLS}/generate_appcast" ${SPARKLE_KEY[@]+"${SPARKLE_KEY[@]}"} --download-url-prefix "${SPARKLE_FEED_URL%/*}/" \
    ${URGENT_BUILD:+--critical-update-version "${URGENT_BUILD}"} "${STAGING}/updates"
# Also verify the actual signature written into appcast.xml matches the archive.
FEED_SIG="$(python3 -c '
import re, sys
xml = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"<item>[\s\S]*?<sparkle:version>" + re.escape(sys.argv[2]) + r"</sparkle:version>[\s\S]*?sparkle:edSignature=\"([^\"]+)\"", xml)
if not m:
    sys.exit(1)
print(m.group(1))
' "${STAGING}/updates/appcast.xml" "${WTP_BUILD}")"
swift scripts/verify-update-signature.swift "${SPARKLE_PUBLIC_KEY}" "${STAGED_ARCHIVE}" "${FEED_SIG}"
FEED_URGENT="$(python3 scripts/urgent-build.py "${STAGING}/updates/appcast.xml" "${WTP_BUILD}")"
if [[ "${FEED_URGENT}" != "${URGENT_BUILD}" ]]; then
    echo "The feed marks build '${FEED_URGENT}' urgent, not '${URGENT_BUILD}'." >&2
    exit 1
fi
# Only expose artifacts after signing and feed generation both succeed.
# Roll back to the previous updates directory if the swap fails partway.
BACKUP="${UPDATES}.prev.$$"
rm -rf "${BACKUP}"
if [[ -d "${UPDATES}" ]]; then
    mv "${UPDATES}" "${BACKUP}"
fi
if ! mv "${STAGING}/updates" "${UPDATES}"; then
    if [[ -d "${BACKUP}" ]]; then
        mv "${BACKUP}" "${UPDATES}" || true
    fi
    exit 1
fi
rm -rf "${BACKUP}"

if [[ -n "${URGENT_BUILD}" ]]; then
    echo "Urgent for copies older than build ${URGENT_BUILD}."
fi
echo "Prepared ${ARCHIVE}, ${UPDATES}/appcast.xml and .build/WhatThePort.dmg"
echo "Publish the updates directory at ${SPARKLE_FEED_URL%/*}/ and replace the website download with .build/WhatThePort.dmg."
