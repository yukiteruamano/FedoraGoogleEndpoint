#!/bin/bash

# Build a patched, unpacked copy of the Google Endpoint Verification extension
# that takes osVersion and diskEncrypted from the native helper instead of
# Chrome's own reportingPrivate.getDeviceInfo (which on Flatpak reports the
# runtime os-release version and on btrfs/composefs reports diskEncrypted
# false).
#
# The extension ID is preserved by adding the original public key ("key") from
# the CRX to manifest.json, so native messaging allowed_origins and the
# enterprise.reportingPrivate permission allowlist keep working.
#
# Usage: ./patch-extension.sh [--crx FILE] [-o DIR] [--help]
#   --crx FILE  use a local CRX instead of downloading it from the Web Store
#   -o DIR      output directory (default: <XDG download dir>/endpoint-verification-patched)
#
# Load the result with chrome://extensions -> Developer mode -> Load unpacked,
# after uninstalling the Web Store copy of the extension.

set -euo pipefail

EXT_ID=callobklhcbilhphinckomhgkigmfocg
CRX_URL="https://clients2.google.com/service/update2/crx?response=redirect&prodversion=120.0&acceptformat=crx2,crx3&x=id%3D${EXT_ID}%26uc"
# RSA-2048 SubjectPublicKeyInfo prefix (30 82 01 22 ..., no NUL bytes) used to
# locate Google's public key in the CRX3 header.
PUBKEY_PREFIX_HEX='30 82 01 22 30 0d 06 09 2a 86 48 86 f7 0d 01 01 01 05'
PUBKEY_LEN=294
OLD_JS='osVersion:e.osVersion,diskEncrypted:rw(e.diskEncrypted)'
NEW_JS='osVersion:void 0,diskEncrypted:void 0'

die() {
  echo "patch-extension: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./patch-extension.sh [--crx FILE] [-o DIR] [--help]

  --crx FILE  use a local CRX instead of downloading it from the Web Store
  -o DIR      output directory
              (default: <XDG download dir>/endpoint-verification-patched)

The extension is patched to take osVersion and diskEncrypted from the native
helper, keeping the original extension ID. Load the result with
chrome://extensions -> Developer mode -> Load unpacked.
EOF
}

crx_src=
out=
while [ $# -gt 0 ]; do
  case "$1" in
    --crx)
      [ $# -ge 2 ] || die "--crx needs a file argument"
      crx_src=$2
      shift 2
      ;;
    -o | --output)
      [ $# -ge 2 ] || die "$1 needs a directory argument"
      out=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option: $1 (try --help)"
      ;;
    *)
      [ -z "$crx_src" ] || die "unexpected argument: $1"
      crx_src=$1
      shift
      ;;
  esac
done

if [ -z "$out" ]; then
  if command -v xdg-user-dir >/dev/null 2>&1; then
    dl=$(xdg-user-dir DOWNLOAD)
    [ -n "$dl" ] && [ "$dl" != "$HOME" ] || dl=$HOME/Downloads
  else
    dl=$HOME/Downloads
  fi
  out=$dl/endpoint-verification-patched
fi
[ ! -e "$out" ] || die "$out already exists; remove it or pass -o DIR"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ev-extension.XXXXXX")
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

fetch_crx() {
  local dst=$1
  if command -v curl >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -fL --retry 3 --progress-bar -o "$dst" "$CRX_URL"
  elif command -v wget >/dev/null 2>&1; then
    wget --https-only -O "$dst" "$CRX_URL"
  else
    die "neither curl nor wget found; pass a local CRX with --crx FILE"
  fi
}

crx=$WORK/ext.crx
if [ -n "$crx_src" ]; then
  [ -r "$crx_src" ] || die "cannot read CRX: $crx_src"
  cp -f "$crx_src" "$crx"
else
  echo "Downloading the extension CRX..."
  fetch_crx "$crx"
fi

[ "$(head -c 4 "$crx")" = "Cr24" ] || die "$crx is not a CRX file"

crx_version=$(od -An -tu1 -j4 -N1 "$crx" | awk '{print $1}')
[ "$crx_version" = 3 ] || die "unsupported CRX version $crx_version (expected CRX3)"
hdr_len=$(od -An -tu1 -j8 -N4 "$crx" | awk '{print $1 + $2*256 + $3*65536 + $4*16777216}')
[ "$hdr_len" -gt 0 ] || die "invalid CRX header length"
head -c $((12 + hdr_len)) "$crx" > "$WORK/header.bin"

# Locate Google's RSA public key (DER) in the CRX3 header and base64 it for the
# manifest "key" field.
prefix=$(printf '%b' "$(printf '\\x%s' $PUBKEY_PREFIX_HEX)")
key_off=$(LC_ALL=C grep -abo -F -- "$prefix" "$WORK/header.bin" | head -n 1 | cut -d: -f1 || true)
[ -n "$key_off" ] || die "could not locate the RSA public key in the CRX header"
key_b64=$(dd if="$WORK/header.bin" bs=1 skip="$key_off" count="$PUBKEY_LEN" status=none | base64 -w0)
[ -n "$key_b64" ] || die "failed to extract the public key"

# Verify the extracted key yields the expected extension ID.
hex=$(printf '%s' "$key_b64" | base64 -d | sha256sum | cut -d' ' -f1 | cut -c1-32)
alphabet=abcdefghijklmnop
calc_id=
for ((i = 0; i < 32; i += 2)); do
  byte=$((16#${hex:i:2}))
  calc_id+=${alphabet:$((byte >> 4)):1}${alphabet:$((byte & 15)):1}
done
[ "$calc_id" = "$EXT_ID" ] || die "public key gives extension ID $calc_id, expected $EXT_ID"

ext_dir=$WORK/ext
mkdir -p "$ext_dir"

# Prefer the already-installed extension files (no unzip tool needed), then
# fall back to extracting the CRX zip.
installed=
for root in \
  "$HOME/.var/app/com.google.Chrome/config/google-chrome" \
  "$HOME/.config/google-chrome" \
  "$HOME/.config/chromium"; do
  if [ -d "$root" ]; then
    found=$(find "$root" -type d -path "*/Extensions/$EXT_ID/*_0" 2>/dev/null | sort -V | tail -n 1 || true)
    if [ -n "$found" ]; then
      installed=$found
      break
    fi
  fi
done

if [ -n "$installed" ]; then
  echo "Copying installed extension files from $installed"
  cp -a "$installed/." "$ext_dir/"
else
  zip_len=$(( $(wc -c < "$crx") - 12 - hdr_len ))
  tail -c +$((12 + hdr_len + 1)) "$crx" > "$WORK/ext.zip"
  [ "$zip_len" -gt 0 ] || die "empty CRX payload"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$WORK/ext.zip" -d "$ext_dir"
  elif command -v bsdtar >/dev/null 2>&1; then
    bsdtar -xf "$WORK/ext.zip" -C "$ext_dir"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$WORK/ext.zip" "$ext_dir"
  else
    die "no unzip, bsdtar or python3 to extract the CRX, and no installed extension was found"
  fi
fi

js=$ext_dir/background_service_worker.js
manifest=$ext_dir/manifest.json
[ -r "$js" ] || die "$js not found in the extension files"
[ -r "$manifest" ] || die "$manifest not found in the extension files"

count=$(grep -cF -- "$OLD_JS" "$js" || true)
[ "$count" = 1 ] || die "expected the patch target exactly once in background_service_worker.js, found $count (extension version changed?)"
sed -i "s/osVersion:e\.osVersion,diskEncrypted:rw(e\.diskEncrypted)/$NEW_JS/" "$js"
grep -qF -- "$NEW_JS" "$js" || die "patch did not apply"
! grep -qF -- "$OLD_JS" "$js" || die "old code still present after patch"

if grep -q '"key"[[:space:]]*:' "$manifest"; then
  die "manifest.json already has a key field; refusing to add a second one"
fi
[ "$(head -c 1 "$manifest")" = "{" ] || die "manifest.json does not start with '{'"
sed -i "1s|^{|{\"key\":\"${key_b64}\",|" "$manifest"
grep -qF "\"key\":\"${key_b64}\"" "$manifest" || die "failed to add the key to manifest.json"

mkdir -p "$(dirname "$out")"
mkdir "$out"
cp -a "$ext_dir/." "$out/"

echo
echo "Patched extension written to: $out"
echo "Extension ID preserved: $EXT_ID"
echo
echo "Next steps:"
echo "  1. Uninstall the Web Store copy of Endpoint Verification (same ID)."
echo "  2. Open chrome://extensions, enable Developer mode, Load unpacked -> $out"
echo "  3. Check that the listed ID is $EXT_ID."
echo "  4. If Flatpak Chrome cannot see the directory, grant it:"
echo "     flatpak override --user --filesystem=\"$out\" com.google.Chrome"
echo "     (using the XDG download directory avoids this)."
echo "  5. If an enterprise policy force-installs Endpoint Verification, remove it"
echo "     from the force-install policy first or it will replace the patched copy."
