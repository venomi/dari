#!/bin/bash
# Downloads the scrcpy server that Android sessions run on the phone into
# vendor/scrcpy/, and checks it against the SHA-256 GitHub publishes for the
# release. build-app.sh copies it into the app.
#
# The server only works with a client of the same version: keep VERSION equal to
# AndroidServer.version in Sources/Dari/Android/AndroidSession.swift, and check
# the protocol (doc/develop.md, control_msg.c, Streamer.java) when changing it.
set -euo pipefail

VERSION="5.1"
SHA256="7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="${ROOT}/vendor/scrcpy"
FILE="${DIR}/scrcpy-server-v${VERSION}"
URL="https://github.com/Genymobile/scrcpy/releases/download/v${VERSION}/scrcpy-server-v${VERSION}"
LICENSE_URL="https://raw.githubusercontent.com/Genymobile/scrcpy/v${VERSION}/LICENSE"

check() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "${SHA256}" ]; }

mkdir -p "${DIR}"
if ! check "${FILE}"; then
    echo "  Downloading scrcpy server v${VERSION}..."
    curl -fsSL -o "${FILE}.download" "${URL}"
    if ! check "${FILE}.download"; then
        rm -f "${FILE}.download"
        echo "error: scrcpy-server-v${VERSION} does not match its SHA-256" >&2
        exit 1
    fi
    mv "${FILE}.download" "${FILE}"
fi
if [ ! -s "${DIR}/LICENSE" ]; then
    curl -fsSL -o "${DIR}/LICENSE" "${LICENSE_URL}"
fi
echo "  scrcpy server v${VERSION}: ${FILE}"
