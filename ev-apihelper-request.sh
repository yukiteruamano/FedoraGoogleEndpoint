#!/bin/bash

# Send a device/info request to the Endpoint Verification apihelper inside the
# Google Chrome Flatpak sandbox and print the raw JSON response.
#
# Usage: ./ev-apihelper-request.sh

set -eu

APP=com.google.Chrome
ORIGIN=chrome-extension://kngjcibmkbngcpnaoafbgkicpgmdehje/
HELPER=/opt/google/endpoint-verification/bin/apihelper
# Must stay in sync with the 4-byte length prefix below (205 bytes).
REQ='{"action":"device/info","id":"test","input":{"hints":["osVersion","deviceHostName","screenLockSecured","diskEncrypted","deviceModel","deviceSerialNumber","deviceMacAddresses","osFirewall"],"unsafe":false}}'

die() {
  echo "ev-apihelper-request: $*" >&2
  exit 1
}

command -v flatpak >/dev/null 2>&1 || die "flatpak not found"
flatpak info "$APP" >/dev/null 2>&1 || die "$APP is not installed"

# Native messaging framing: 4-byte little-endian length (205) plus the JSON
# payload. apihelper exits with code 5 when stdin closes after answering;
# that is expected for this binary.
printf '\315\000\000\000%s' "$REQ" \
  | flatpak run --command=sh "$APP" -c "$HELPER $ORIGIN" \
  | tail -c +5
echo
