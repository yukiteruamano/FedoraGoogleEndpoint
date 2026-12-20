#!/bin/bash

# Install the Google Endpoint Verification native helper on Fedora Workstation
# and Fedora Atomic (Silverblue, Kinoite) and wire it to whichever Google
# Chrome is detected: native RPM or Flatpak.
#
# Usage: ./install.sh [--dry-run | --check] [--spawn] [--help]
#   (default)  install or upgrade the helper, the systemd unit and the Chrome
#              integration for every detected Chrome.
#   --dry-run  print what would be done and change nothing.
#   --check    verify an existing installation; exit 1 if anything is missing.
#   --spawn    Flatpak Chrome fallback: run the helper on the host through
#              flatpak-spawn, which needs the broad org.freedesktop.Flatpak
#              permission. The default runs apihelper inside the sandbox and
#              only needs read-only access to the install prefix.
#
# Run as your normal user; sudo is requested only for the system-wide steps.

set -euo pipefail

PREFIX=/opt/google/endpoint-verification
HOST_NAME=com.google.endpoint_verification.api_helper
NATIVE_MANIFEST_DIR=/etc/opt/chrome/native-messaging-hosts
UNIT=endpoint-verification.service
SYSFS_UNIT=endpoint-verification-sysfs.service
FLATPAK_APP=com.google.Chrome

# Google's Debian package, the source of the proprietary binaries. VERSION in
# the old SlackBuild was the build date of DEBVER: epoch-ms 1765828494702 is
# 2025-12-15 19:54 UTC.
DEBNAM=endpoint-verification
DEBVER=1765828494702-842239260
DEBFILE=${DEBNAM}_${DEBVER}_amd64.deb
REF_MANIFEST=chrome-$DEBNAM.json
DEBSHA256=2ea825143fd56a10d6ae3a3f2719cd47833479f7dd3faa6eed7f62ce2d0ac664
DEBURL=https://packages.cloud.google.com/apt/pool/endpoint-verification/endpoint-verification_1765828494702-842239260_amd64_3bcef7ad4e9e6bf8b16dae869190fca7.deb
# Hash of Google's device_state.sh the patches below were written against.
STATE_SHA256=fc8b000a38308e63067af0f7caade932f4801a6a7f21209b0481b729d01ed398

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEBPATH=$HERE/$DEBFILE

MODE=install
SPAWN=0
FAILS=0
WORK=
OS_VERSION=unknown
ATOMIC=0
CONTAINER=0
CHROME_NATIVE=0
CHROME_FLATPAK=

die() {
  echo "install.sh: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./install.sh [--dry-run | --check] [--spawn] [--help]

  (no option)  install or upgrade the helper, systemd unit and Chrome wiring
  --dry-run    print the actions that would be taken and change nothing
  --check      verify an existing installation; exit 1 if anything is missing
  --spawn      Flatpak Chrome fallback via flatpak-spawn (needs the broad
               org.freedesktop.Flatpak permission)
  --help       show this help

Run as your normal user; sudo is requested only for the system-wide steps.
EOF
}

pass() { echo "[ OK ] $*"; }
fail() {
  echo "[FAIL] $*"
  FAILS=$((FAILS + 1))
}
skip() { echo "[SKIP] $*"; }

cleanup() {
  if [ -n "$WORK" ]; then
    rm -rf "$WORK"
  fi
  rm -f "$HERE/.$DEBFILE.tmp"
}

detect_platform() {
  [ -r /etc/os-release ] || die "/etc/os-release not readable"
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = fedora ] || die "unsupported distribution: ${PRETTY_NAME:-unknown} (Fedora only)"
  OS_VERSION=${VERSION_ID:-unknown}
  if [ -e /run/ostree-booted ]; then
    ATOMIC=1
  else
    ATOMIC=0
  fi
  if [ -e /run/.containerenv ]; then
    CONTAINER=1
  else
    CONTAINER=0
  fi
}

detect_chrome() {
  CHROME_NATIVE=0
  if command -v google-chrome >/dev/null 2>&1 \
    || command -v google-chrome-stable >/dev/null 2>&1 \
    || [ -x /opt/google/chrome/google-chrome ]; then
    CHROME_NATIVE=1
  fi
  CHROME_FLATPAK=
  if command -v flatpak >/dev/null 2>&1 && flatpak info "$FLATPAK_APP" >/dev/null 2>&1; then
    CHROME_FLATPAK=$FLATPAK_APP
  fi
}

print_detection() {
  local edition
  if [ "$CONTAINER" = 1 ]; then
    edition="container"
  elif [ "$ATOMIC" = 1 ]; then
    edition="atomic"
  else
    edition="Workstation"
  fi
  echo "System: Fedora $OS_VERSION ($edition)"
  if [ "$CHROME_NATIVE" = 1 ]; then
    echo "Native Chrome: detected"
  else
    echo "Native Chrome: not detected"
  fi
  if [ -n "$CHROME_FLATPAK" ]; then
    echo "Flatpak Chrome: $CHROME_FLATPAK"
  else
    echo "Flatpak Chrome: not detected"
  fi
}

sha256_ok() {
  [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]
}

# Copy the data.tar.* member out of the .deb (an ar archive) without needing
# binutils' ar, which a stock Fedora Workstation/Atomic may not have.
deb_data_member() {
  local deb=$1 outdir=$2 offset=8 hdr name size member=
  while :; do
    hdr=$(tail -c +"$((offset + 1))" "$deb" 2>/dev/null | head -c 60; printf x)
    hdr=${hdr%x}
    [ "${#hdr}" -eq 60 ] || break
    name=${hdr:0:16}
    name=${name%% *}
    name=${name%/}
    size=${hdr:48:10}
    size=${size// /}
    case "$name" in
      data.tar.*)
        tail -c +"$((offset + 61))" "$deb" | head -c "$size" > "$outdir/$name"
        member=$outdir/$name
        break
        ;;
    esac
    offset=$((offset + 60 + size + size % 2))
  done
  [ -n "$member" ] || die "$deb: no data.tar.* member found"
  echo "$member"
}

ensure_deb() {
  if [ -f "$DEBPATH" ]; then
    sha256_ok "$DEBPATH" "$DEBSHA256" || die "sha256 mismatch for $DEBPATH; delete it and run again"
    echo "Using $DEBFILE (sha256 OK)"
    return
  fi
  echo "Downloading $DEBURL"
  if command -v curl >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -fL --retry 3 --progress-bar -o "$WORK/$DEBFILE" "$DEBURL"
  elif command -v wget >/dev/null 2>&1; then
    wget --https-only -O "$WORK/$DEBFILE" "$DEBURL"
  else
    die "neither curl nor wget found"
  fi
  sha256_ok "$WORK/$DEBFILE" "$DEBSHA256" || die "sha256 mismatch for downloaded $DEBFILE; discarded"
  install -m 0644 "$WORK/$DEBFILE" "$HERE/.$DEBFILE.tmp"
  mv -f "$HERE/.$DEBFILE.tmp" "$DEBPATH"
  echo "Downloaded $DEBFILE (sha256 OK)"
}

# Replace a shell function in device_state.sh with the body in $3.
splice_function() {
  local state=$1 fn=$2 snippet=$3 tmp=$1.new
  awk -v fn="$fn" -v snippet="$snippet" '
    !drop && $0 == fn "() {" { drop = 1 }
    drop && /^\}$/ {
      while ((getline line < snippet) > 0) print line
      close(snippet)
      drop = 0
      next
    }
    !drop { print }
  ' "$state" > "$tmp"
  mv "$tmp" "$state"
}

build_stage() {
  local extract=$WORK/extract stage=$WORK/stage
  local inst=$stage/opt/google/endpoint-verification
  local state=$inst/bin/device_state.sh data_tar snippet tool
  local missing_tools=

  for snippet in device_state-screenlock.sh device_state-disk-encrypted.sh device_state-desktop-env.sh \
    ev-sysfs-overlay.sh "$SYSFS_UNIT"; do
    [ -r "$HERE/$snippet" ] || die "$HERE/$snippet not found"
  done

  mkdir -p "$extract" "$inst/share/native-messaging-hosts" \
    "$stage/etc/opt/chrome/native-messaging-hosts" "$stage/lib/systemd/system"
  data_tar=$(deb_data_member "$DEBPATH" "$extract")
  tar -xf "$data_tar" -C "$extract" --no-same-owner

  cp -a "$extract/opt/google/endpoint-verification/." "$inst/"
  cp -a "$extract/etc/opt/chrome/native-messaging-hosts/." "$stage/etc/opt/chrome/native-messaging-hosts/"
  cp -a "$extract/lib/systemd/system/$UNIT" "$stage/lib/systemd/system/$UNIT"
  # Run the script through /bin/sh with the redirect inside the command, so
  # systemd itself (init_t) neither executes a usr_t script nor opens the
  # output file under /opt on SELinux-enforcing Fedora hosts.
  sed -i \
    -e "s|^ExecStart=.*|ExecStart=/bin/sh -c 'exec $PREFIX/bin/device_state.sh init > $PREFIX/var/lib/device_attrs'|" \
    -e '/^StandardOutput=file:/d' \
    "$stage/lib/systemd/system/$UNIT"
  grep -qxF "ExecStart=/bin/sh -c 'exec $PREFIX/bin/device_state.sh init > $PREFIX/var/lib/device_attrs'" \
    "$stage/lib/systemd/system/$UNIT" \
    || die "failed to patch ExecStart in $UNIT"
  if grep -q '^StandardOutput=' "$stage/lib/systemd/system/$UNIT"; then
    die "failed to remove StandardOutput from $UNIT"
  fi
  # Reference manifest only: a Flatpak browser reads the per-user one that
  # ev-flatpak-setup writes.
  cp -a "$stage/etc/opt/chrome/native-messaging-hosts/$HOST_NAME.json" \
    "$inst/share/native-messaging-hosts/$REF_MANIFEST"

  # Make device_state.sh aware of Fedora and of the Flatpak sandbox.
  # - Flatpak bind-mounts the host os-release at /run/host/os-release (or
  #   /run/host/etc/os-release in some versions).
  # - The script runs with "set -u" and dies at the first printf of a value it
  #   could not collect (no ufw.conf, unreadable serial), so default them.
  # - Fedora ships udevadm in /usr/bin.
  # - xfconf-query is optional; the script reports UNKNOWN without it.
  # - Interfaces such as WireGuard expose an empty address file; drop those
  #   empty lines and not only 00:00:00:00:00:00.
  sha256_ok "$state" "$STATE_SHA256" \
    || die "device_state.sh sha256 mismatch: upstream script changed, review the patches"
  chmod 755 "$state"
  sed -i \
    -e '/^  OS_INFO_FILE=\/etc\/os-release$/a\  if [ -r /run/host/os-release ]; then\n    OS_INFO_FILE=/run/host/os-release\n  elif [ -r /run/host/etc/os-release ]; then\n    OS_INFO_FILE=/run/host/etc/os-release\n  fi' \
    -e 's/\*ubuntu\*|\*debian\*)/*ubuntu*|*debian*|*fedora*)/' \
    -e '/^ACTION=\${1:-default}$/a\SERIAL_NUMBER=\nOS_VERSION=\nOS_FIREWALL=\nMODEL=\nMAC_ADDRESSES=\nDESKTOP_ENV=\nSCREENLOCK_ENABLED=' \
    -e 's|^UDEVADM=/bin/udevadm$|UDEVADM=/usr/bin/udevadm|' \
    -e 's|^LSBLK=/bin/lsblk$|&\nXFCONF_QUERY=/usr/bin/xfconf-query|' \
    -e 's#| "\$GREP" -v 00:00:00:00:00:00)#| "$GREP" -v 00:00:00:00:00:00 | "$GREP" -v "^$")#' \
    "$state"

  # Fedora roots are btrfs by default, which breaks upstream's stat-major
  # disk encryption probe; screen locks on KDE, XFCE, i3 and sway were only
  # known for GNOME/Cinnamon upstream.
  splice_function "$state" get_disk_encrypted "$HERE/device_state-disk-encrypted.sh"
  splice_function "$state" get_screenlock_value "$HERE/device_state-screenlock.sh"
  sed -i -e '/"screen_lock_secured: %s\\n" "\$SCREENLOCK_ENABLED"$/r '"$HERE/device_state-desktop-env.sh" \
    "$state"

  local -a markers=(
    'run/host/os-release'
    '\*fedora\*'
    '| "$GREP" -v "^$")'
    '^OS_FIREWALL=$'
    '^MAC_ADDRESSES=$'
    '^DESKTOP_ENV=$'
    '^UDEVADM=/usr/bin/udevadm$'
    '^XFCONF_QUERY=/usr/bin/xfconf-query$'
    '^get_disk_encrypted() {$'
    '^  ROOT_DEV='
    '^get_kde_screenlock() {$'
    '^get_xfce_screenlock() {$'
    '^get_wm_screenlock() {$'
    '"desktop_env: '
  )
  for pat in "${markers[@]}"; do
    grep -q -- "$pat" "$state" || die "patch failed: '$pat' not found in device_state.sh"
  done
  sh -n "$state" || die "patched device_state.sh is not valid POSIX sh"

  # The script hardcodes absolute tool paths; warn about any missing here.
  while IFS= read -r tool; do
    [ -z "$tool" ] && continue
    [ -x "$tool" ] || missing_tools="$missing_tools $tool"
  done < <(sed -n 's|^[A-Z_]*=\(/[a-z/]*\)$|\1|p' "$state")
  [ -z "$missing_tools" ] \
    || echo "warning: tools used by device_state.sh not found:$missing_tools" >&2
}

# Install a root-owned file by writing a sibling and renaming it into place, so
# an upgrade does not fail with ETXTBSY while apihelper is running.
put_root() {
  local mode=$1 src=$2 dst=$3
  sudo install -m "$mode" -o root -g root "$src" "$dst.new"
  sudo mv -f "$dst.new" "$dst"
}

relabel() {
  if command -v restorecon >/dev/null 2>&1; then
    # Best effort: never abort a good install because SELinux reported an error.
    sudo restorecon "$@" || echo "warning: restorecon $* failed" >&2
  fi
}

install_system() {
  local stage=$WORK/stage
  local inst=$stage/opt/google/endpoint-verification

  command -v sudo >/dev/null 2>&1 || die "sudo not found; run as a user that can use sudo"
  echo "Requesting sudo for the system-wide steps..."
  sudo -v

  # Variable data (var/lib/device_attrs) is left in place across upgrades.
  sudo install -d -m 0755 /opt/google "$PREFIX/bin" "$PREFIX/var/lib" \
    "$PREFIX/share/native-messaging-hosts"
  put_root 0755 "$inst/bin/apihelper" "$PREFIX/bin/apihelper"
  put_root 0755 "$inst/bin/device_state.sh" "$PREFIX/bin/device_state.sh"
  put_root 0755 "$HERE/ev-flatpak-setup.sh" "$PREFIX/bin/ev-flatpak-setup"
  put_root 0755 "$HERE/ev-sysfs-overlay.sh" "$PREFIX/bin/ev-sysfs-overlay"
  put_root 0644 "$inst/share/native-messaging-hosts/$REF_MANIFEST" \
    "$PREFIX/share/native-messaging-hosts/$REF_MANIFEST"

  if [ "$CHROME_NATIVE" = 1 ]; then
    sudo install -d -m 0755 "$NATIVE_MANIFEST_DIR"
    put_root 0644 "$stage/etc/opt/chrome/native-messaging-hosts/$HOST_NAME.json" \
      "$NATIVE_MANIFEST_DIR/$HOST_NAME.json"
    relabel "$NATIVE_MANIFEST_DIR/$HOST_NAME.json"
  fi

  relabel -R "$PREFIX"
}

install_service() {
  local stage=$WORK/stage

  put_root 0644 "$stage/lib/systemd/system/$UNIT" "/etc/systemd/system/$UNIT"
  relabel "/etc/systemd/system/$UNIT"
  put_root 0644 "$HERE/$SYSFS_UNIT" "/etc/systemd/system/$SYSFS_UNIT"
  relabel "/etc/systemd/system/$SYSFS_UNIT"
  sudo systemctl daemon-reload
  sudo systemctl enable "$UNIT" "$SYSFS_UNIT"
  sudo systemctl restart "$UNIT"
  sudo systemctl restart "$SYSFS_UNIT"
  # Make the generated state readable by the per-user apihelper.
  sudo chmod 0644 "$PREFIX/var/lib/device_attrs"
}

install_flatpak() {
  local -a args=()

  [ -n "$CHROME_FLATPAK" ] || return 0
  if [ "$SPAWN" = 1 ]; then
    args+=(--spawn)
  fi
  EV_FLATPAK_APP=$CHROME_FLATPAK "$PREFIX/bin/ev-flatpak-setup" "${args[@]}"
  if [ "$SPAWN" = 1 ]; then
    echo "WARNING: org.freedesktop.Flatpak lets anything inside $CHROME_FLATPAK run commands on the host."
    flatpak override --user --talk-name=org.freedesktop.Flatpak "$CHROME_FLATPAK"
  else
    flatpak override --user --filesystem="$PREFIX:ro" "$CHROME_FLATPAK"
  fi
  echo "Restart $CHROME_FLATPAK, open the Endpoint Verification extension and click 'Sync Now'."
}

dry_run() {
  print_detection
  echo
  echo "Dry run: nothing will be changed."
  if [ -f "$DEBPATH" ]; then
    if sha256_ok "$DEBPATH" "$DEBSHA256"; then
      echo "[dry-run] $DEBFILE present, sha256 OK"
    else
      echo "[dry-run] WARNING: $DEBPATH present with a wrong sha256; a real run would fail"
    fi
  else
    echo "[dry-run] would download $DEBURL"
    echo "[dry-run]   and verify sha256 $DEBSHA256"
  fi
  echo "[dry-run] would extract $DEBFILE and patch device_state.sh (sha256 $STATE_SHA256)"
  echo "[dry-run] would request sudo, then install files under $PREFIX"
  if [ "$CHROME_NATIVE" = 1 ]; then
    echo "[dry-run] native Chrome detected; would install $NATIVE_MANIFEST_DIR/$HOST_NAME.json"
  else
    echo "[dry-run] native Chrome not detected; would skip $NATIVE_MANIFEST_DIR"
  fi
  echo "[dry-run] would install /etc/systemd/system/$UNIT, enable it and (re)start it"
  echo "[dry-run] would install $PREFIX/bin/ev-sysfs-overlay"
  echo "[dry-run] would install /etc/systemd/system/$SYSFS_UNIT, enable it and (re)start it"
  echo "[dry-run]   (overlays /sys/dev/block with 0:0 -> dm-crypt when / is dm-crypt backed"
  echo "[dry-run]    and its major is 0 or Flatpak Chrome is installed)"
  if [ -n "$CHROME_FLATPAK" ]; then
    if [ "$SPAWN" = 1 ]; then
      echo "[dry-run] Flatpak Chrome $CHROME_FLATPAK detected; would write its manifest with --spawn"
      echo "[dry-run]   and run: flatpak override --user --talk-name=org.freedesktop.Flatpak $CHROME_FLATPAK"
    else
      echo "[dry-run] Flatpak Chrome $CHROME_FLATPAK detected; would write its manifest"
      echo "[dry-run]   and run: flatpak override --user --filesystem=$PREFIX:ro $CHROME_FLATPAK"
    fi
  else
    echo "[dry-run] Flatpak Chrome not detected; would skip the Flatpak setup"
  fi
}

check_installation() {
  local state=$PREFIX/bin/device_state.sh f manifest wrapper pat markers
  local flatpak_config perm perm_opt out serial encrypted

  FAILS=0
  print_detection
  echo

  for f in bin/apihelper bin/device_state.sh bin/ev-flatpak-setup bin/ev-sysfs-overlay; do
    if [ -x "$PREFIX/$f" ]; then
      pass "$PREFIX/$f executable"
    else
      fail "$PREFIX/$f missing or not executable"
    fi
  done

  if [ -r "$PREFIX/share/native-messaging-hosts/$REF_MANIFEST" ]; then
    pass "reference manifest installed"
  else
    fail "reference manifest missing ($PREFIX/share/native-messaging-hosts/$REF_MANIFEST)"
  fi

  if [ -x "$state" ]; then
    markers=1
    for pat in 'run/host/os-release' '\*fedora\*' '| "$GREP" -v "^$")' '^  ROOT_DEV=' '^get_kde_screenlock() {$' '"desktop_env: '; do
      grep -q -- "$pat" "$state" || markers=0
    done
    if [ "$markers" = 1 ] && sh -n "$state" 2>/dev/null; then
      pass "device_state.sh patched (Fedora, Flatpak, btrfs disk encryption, screen locks)"
    else
      fail "device_state.sh is not the patched version (re-run ./install.sh)"
    fi
  fi

  if [ -f "/etc/systemd/system/$UNIT" ]; then
    if grep -qxF "ExecStart=/bin/sh -c 'exec $PREFIX/bin/device_state.sh init > $PREFIX/var/lib/device_attrs'" \
      "/etc/systemd/system/$UNIT"; then
      pass "systemd unit installed (SELinux-friendly ExecStart)"
    else
      fail "systemd unit is not the current version (re-run ./install.sh)"
    fi
  else
    fail "systemd unit missing (/etc/systemd/system/$UNIT)"
  fi
  if systemctl is-enabled --quiet "$UNIT" 2>/dev/null; then
    pass "systemd unit enabled"
  else
    fail "systemd unit not enabled"
  fi
  if systemctl is-active --quiet "$UNIT" 2>/dev/null; then
    pass "systemd unit active"
  else
    fail "systemd unit not active"
  fi
  if [ -f "/etc/systemd/system/$SYSFS_UNIT" ]; then
    pass "sysfs overlay unit installed"
  else
    fail "sysfs overlay unit missing (/etc/systemd/system/$SYSFS_UNIT)"
  fi
  if systemctl is-enabled --quiet "$SYSFS_UNIT" 2>/dev/null; then
    pass "sysfs overlay unit enabled"
  else
    fail "sysfs overlay unit not enabled"
  fi
  if systemctl is-active --quiet "$SYSFS_UNIT" 2>/dev/null; then
    pass "sysfs overlay unit active"
  else
    fail "sysfs overlay unit not active"
  fi
  if [ -r "$PREFIX/var/lib/device_attrs" ] \
    && grep -q '^serial_number:' "$PREFIX/var/lib/device_attrs" \
    && grep -q '^disk_encrypted:' "$PREFIX/var/lib/device_attrs"; then
    pass "device_attrs generated"
  else
    fail "device_attrs missing, unreadable or incomplete ($PREFIX/var/lib/device_attrs)"
  fi
  if out=$("$PREFIX/bin/device_state.sh" 2>/dev/null); then
    if printf '%s\n' "$out" | grep -q '^serial_number:' \
      && printf '%s\n' "$out" | grep -q '^disk_encrypted:'; then
      pass "device_state.sh output includes serial_number and disk_encrypted"
      serial=$(printf '%s\n' "$out" | sed -n 's/^serial_number: *//p')
      encrypted=$(printf '%s\n' "$out" | sed -n 's/^disk_encrypted: *//p')
      if [ -z "$serial" ] || [ "$serial" = '\"\"' ]; then
        fail "device_attrs has an empty serial_number (check /sys/class/dmi/id/product_serial as root)"
      else
        pass "serial_number present in device_attrs"
      fi
      case "$encrypted" in
        ENABLED) pass "disk_encrypted: ENABLED" ;;
        DISABLED) echo "[INFO] disk_encrypted: DISABLED" ;;
        *) fail "disk_encrypted: ${encrypted:-missing} (expected ENABLED or DISABLED)" ;;
      esac
    else
      fail "device_state.sh output lacks serial_number/disk_encrypted (device_attrs missing or unreadable)"
    fi
  else
    fail "device_state.sh failed to run"
  fi

  if probe=$("$PREFIX/bin/ev-sysfs-overlay" check 2>&1); then
    pass "Chrome diskEncrypted probe: $probe"
  else
    fail "Chrome diskEncrypted probe: $probe"
  fi

  if [ "$CHROME_NATIVE" = 0 ]; then
    skip "native Chrome not detected"
  elif [ -r "$NATIVE_MANIFEST_DIR/$HOST_NAME.json" ] \
    && grep -qF "\"path\": \"$PREFIX/bin/apihelper\"" "$NATIVE_MANIFEST_DIR/$HOST_NAME.json"; then
    pass "native Chrome manifest installed"
  else
    fail "native Chrome manifest missing or wrong path ($NATIVE_MANIFEST_DIR/$HOST_NAME.json)"
  fi

  if [ -z "$CHROME_FLATPAK" ]; then
    skip "Flatpak Chrome not detected"
  else
    flatpak_config=$HOME/.var/app/$CHROME_FLATPAK/config/google-chrome/NativeMessagingHosts
    manifest=$flatpak_config/$HOST_NAME.json
    wrapper=$HOME/.var/app/$CHROME_FLATPAK/data/bin/endpoint-verification-wrapper.sh
    if [ -r "$manifest" ] \
      && grep -qF "\"path\": \"$PREFIX/bin/apihelper\"" "$manifest"; then
      pass "Flatpak Chrome manifest installed (sandbox)"
      perm=$PREFIX:ro
      perm_opt=--filesystem=$PREFIX:ro
    elif [ -r "$manifest" ] && grep -qF "\"path\": \"$wrapper\"" "$manifest"; then
      if [ -x "$wrapper" ]; then
        pass "Flatpak Chrome manifest installed (--spawn wrapper)"
      else
        fail "Flatpak Chrome spawn wrapper missing ($wrapper)"
      fi
      perm=org.freedesktop.Flatpak
      perm_opt=--talk-name=org.freedesktop.Flatpak
    else
      fail "Flatpak Chrome manifest missing or wrong path ($manifest)"
      perm=
      perm_opt=
    fi
    if [ -n "$perm" ]; then
      if flatpak override --user --show "$CHROME_FLATPAK" 2>/dev/null \
        | grep -qF -- "$perm"; then
        pass "Flatpak Chrome permission granted"
      else
        fail "Flatpak Chrome permission missing (flatpak override --user $perm_opt $CHROME_FLATPAK)"
      fi
    fi
  fi

  echo
  if [ "$FAILS" -eq 0 ]; then
    echo "Installation OK."
  else
    echo "$FAILS check(s) failed."
    exit 1
  fi
}

main() {
  local arg

  for arg in "$@"; do
    case "$arg" in
      --check)
        if [ "$MODE" = dry-run ]; then
          die "--check and --dry-run are mutually exclusive"
        fi
        MODE=check
        ;;
      --dry-run)
        if [ "$MODE" = check ]; then
          die "--check and --dry-run are mutually exclusive"
        fi
        MODE=dry-run
        ;;
      --spawn) SPAWN=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown option: $arg (try --help)" ;;
    esac
  done

  [ "$(id -u)" -ne 0 ] || die "run as your normal user, not root; sudo is requested when needed"

  detect_platform
  if [ "$CONTAINER" = 1 ] && [ "$MODE" = install ]; then
    die "running inside a container; run install.sh on the Fedora host"
  fi
  detect_chrome

  case "$MODE" in
    check)
      check_installation
      ;;
    dry-run)
      dry_run
      ;;
    install)
      print_detection
      echo
      WORK=$(mktemp -d "${TMPDIR:-/tmp}/endpoint-verification.XXXXXX")
      trap cleanup EXIT
      ensure_deb
      build_stage
      install_system
      install_service
      install_flatpak
      echo
      echo "Installed. Restart Chrome (if it is open), then run ./install.sh --check to verify."
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
