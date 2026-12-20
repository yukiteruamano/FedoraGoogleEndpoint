#!/bin/bash

# Read-only health check for the Endpoint Verification helper, its patches and
# the /sys/dev/block overlay that makes Chrome's diskEncrypted probe report the
# real LUKS state.
#
# Usage: ./ev-check.sh
# Run as your normal user: nothing is changed and no sudo is needed. Prints one
# line per check and exits 1 when any check fails.

set -uo pipefail

PREFIX=/opt/google/endpoint-verification
UNIT=endpoint-verification.service
SYSFS_UNIT=endpoint-verification-sysfs.service
FLATPAK_APP=com.google.Chrome
HOST_NAME=com.google.endpoint_verification.api_helper
NATIVE_MANIFEST=/etc/opt/chrome/native-messaging-hosts/$HOST_NAME.json
OVERLAY_ROOT=/var/lib/endpoint-verification-overlay
SYSFS_BLOCK=/sys/dev/block

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

OK=0
FAIL=0
WARN=0

pass() { echo "[ OK ] $*"; OK=$((OK + 1)); }
fail() { echo "[FAIL] $*"; FAIL=$((FAIL + 1)); }
warn() { echo "[WARN] $*"; WARN=$((WARN + 1)); }
info() { echo "[INFO] $*"; }
skip() { echo "[SKIP] $*"; }

section() {
  echo
  echo "== $* =="
}

root_owned() {
  local owner
  owner=$(stat -c '%U:%G' "$1" 2>/dev/null || echo '?')
  [ "$owner" = root:root ]
}

not_writable() {
  local mode
  mode=$(stat -c '%a' "$1" 2>/dev/null || echo 777)
  [ $((8#$mode & 8#022)) -eq 0 ]
}

check_root_path() {
  local f=$1
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    fail "$f missing"
    return 1
  fi
  if ! root_owned "$f"; then
    fail "$f owner is $(stat -c '%U:%G' "$f" 2>/dev/null), expected root:root"
    return 1
  fi
  if ! not_writable "$f"; then
    fail "$f mode $(stat -c '%a' "$f" 2>/dev/null) is group or world writable"
    return 1
  fi
  pass "$f root-owned (mode $(stat -c '%a' "$f" 2>/dev/null))"
  return 0
}

root_major() {
  local hex
  hex=$(stat -c '%t' / 2>/dev/null || echo 0)
  printf '%d\n' "$((16#${hex:-0}))"
}

lowercase() {
  tr 'A-Z' 'a-z'
}

check_files() {
  local f bad

  section "Installed files"
  for f in bin/apihelper bin/device_state.sh bin/ev-flatpak-setup bin/ev-sysfs-overlay; do
    if [ ! -e "$PREFIX/$f" ]; then
      fail "$PREFIX/$f missing"
      continue
    fi
    if [ ! -x "$PREFIX/$f" ]; then
      fail "$PREFIX/$f not executable"
    fi
    check_root_path "$PREFIX/$f" || true
  done

  if [ -d "$PREFIX" ]; then
    # Symlinks always have mode 0777 and are useless to test for write bits;
    # their target and own ownership are what matters.
    bad=$(find "$PREFIX" -xdev \( ! -user root -o ! -group root -o \( ! -type l -a -perm /022 \) \) -print 2>/dev/null)
    if [ -n "$bad" ]; then
      fail "non-root-owned or group/world-writable files under $PREFIX:"
      printf '%s\n' "$bad" | sed 's/^/       /'
    else
      pass "whole $PREFIX tree is root-owned and not group/world writable"
    fi
  fi
}

check_device_state() {
  local state out attrs serial enc missing='' pat probe

  section "device_state.sh and device_attrs"
  state=$PREFIX/bin/device_state.sh
  attrs=$PREFIX/var/lib/device_attrs

  if [ -r "$state" ]; then
    for pat in 'run/host/os-release' '\*fedora\*' '| "$GREP" -v "^$")' '^  ROOT_DEV=' '^get_kde_screenlock() {$' '"desktop_env: '; do
      grep -q -- "$pat" "$state" || missing="$missing '$pat'"
    done
    if [ -z "$missing" ]; then
      pass "device_state.sh has the Fedora/btrfs/screenlock patches"
    else
      fail "device_state.sh missing patch markers:$missing"
    fi
  else
    fail "cannot read $state"
  fi

  if [ -r "$attrs" ]; then
    check_root_path "$attrs" || true
    serial=$(sed -n 's/^serial_number: *//p' "$attrs")
    enc=$(sed -n 's/^disk_encrypted: *//p' "$attrs")
    if [ -n "$serial" ] && [ "$serial" != '""' ]; then
      pass "device_attrs has a serial_number"
    else
      fail "device_attrs has an empty or missing serial_number"
    fi
    case "$enc" in
      ENABLED) pass "device_attrs disk_encrypted: ENABLED" ;;
      DISABLED) info "device_attrs disk_encrypted: DISABLED" ;;
      *) fail "device_attrs disk_encrypted: ${enc:-missing} (expected ENABLED or DISABLED)" ;;
    esac
  else
    fail "$attrs missing or unreadable"
  fi

  if [ -x "$state" ]; then
    if out=$("$state" 2>/dev/null); then
      probe=$(printf '%s\n' "$out" | sed -n 's/^disk_encrypted: *//p')
      case "$probe" in
        ENABLED) pass "device_state.sh reports disk_encrypted: ENABLED" ;;
        DISABLED) info "device_state.sh reports disk_encrypted: DISABLED" ;;
        *) fail "device_state.sh reports disk_encrypted: ${probe:-missing}" ;;
      esac
    else
      fail "$state failed to run"
    fi
  fi
}

check_units() {
  local u f unitf sysfsf

  section "Systemd units"
  for u in "$UNIT" "$SYSFS_UNIT"; do
    f=/etc/systemd/system/$u
    if [ -f "$f" ]; then
      check_root_path "$f" || true
    else
      fail "$f missing"
    fi
  done

  unitf=/etc/systemd/system/$UNIT
  sysfsf=/etc/systemd/system/$SYSFS_UNIT
  if [ -r "$unitf" ]; then
    if grep -qxF "ExecStart=/bin/sh -c 'exec $PREFIX/bin/device_state.sh init > $PREFIX/var/lib/device_attrs'" "$unitf"; then
      pass "$UNIT runs device_state.sh through /bin/sh (SELinux-friendly)"
    else
      fail "$UNIT is not the patched version (re-run ./install.sh)"
    fi
  fi
  if [ -r "$sysfsf" ]; then
    if grep -qxF "ExecStart=/bin/sh -c 'exec $PREFIX/bin/ev-sysfs-overlay apply'" "$sysfsf"; then
      pass "$SYSFS_UNIT apply line is current"
    else
      fail "$SYSFS_UNIT is not the current version (re-run ./install.sh)"
    fi
    if grep -qxF "ExecStop=/bin/sh -c 'exec $PREFIX/bin/ev-sysfs-overlay remove'" "$sysfsf"; then
      pass "$SYSFS_UNIT removes the overlay on stop"
    else
      fail "$SYSFS_UNIT stop line is not the current version"
    fi
  fi

  if command -v systemctl >/dev/null 2>&1; then
    for u in "$UNIT" "$SYSFS_UNIT"; do
      if systemctl is-enabled --quiet "$u" 2>/dev/null; then
        pass "$u enabled"
      else
        fail "$u not enabled"
      fi
      if systemctl is-active --quiet "$u" 2>/dev/null; then
        pass "$u active"
      else
        fail "$u not active"
      fi
    done
  else
    skip "systemctl not found; unit state not checked"
  fi
}

check_sysfs_overlay() {
  local major probe_script out tgt uuid d expected actual missing extras bad

  section "Chrome diskEncrypted probe and /sys/dev/block overlay"
  major=$(root_major)
  info "host root device major: $major"

  # Reuse the installed check when available, else the copy in this repo.
  probe_script=
  if [ -x "$PREFIX/bin/ev-sysfs-overlay" ]; then
    probe_script=$PREFIX/bin/ev-sysfs-overlay
  elif [ -x "$HERE/ev-sysfs-overlay.sh" ]; then
    probe_script=$HERE/ev-sysfs-overlay.sh
  fi
  if [ -n "$probe_script" ]; then
    if out=$("$probe_script" check 2>&1); then
      pass "ev-sysfs-overlay check: $out"
    else
      fail "ev-sysfs-overlay check: $out"
    fi
  else
    warn "ev-sysfs-overlay not found; skipping its check"
  fi

  if [ -r "$SYSFS_BLOCK/$major:0/dm/uuid" ]; then
    uuid=$(lowercase < "$SYSFS_BLOCK/$major:0/dm/uuid")
    case "$uuid" in
      crypt-*) pass "Chrome host probe $major:0/dm/uuid resolves to a crypt uuid" ;;
      *) warn "Chrome host probe $major:0/dm/uuid is not crypt: $uuid" ;;
    esac
  else
    info "Chrome host probe: $SYSFS_BLOCK/$major:0/dm/uuid does not exist"
  fi

  if [ "$(awk '$2 == "/sys/dev/block" { print $3; exit }' /proc/mounts)" = overlay ]; then
    pass "/sys/dev/block is an overlay mount"
  else
    info "/sys/dev/block is not an overlay mount (ok when not needed)"
  fi

  if [ -L "$SYSFS_BLOCK/0:0" ]; then
    tgt=$(readlink "$SYSFS_BLOCK/0:0")
    case "$tgt" in
      ../../devices/virtual/block/dm-*) pass "0:0 -> $tgt" ;;
      *) fail "0:0 has an unexpected target: $tgt" ;;
    esac
    if [ -r "$SYSFS_BLOCK/0:0/dm/uuid" ]; then
      uuid=$(lowercase < "$SYSFS_BLOCK/0:0/dm/uuid")
      case "$uuid" in
        crypt-*) pass "0:0/dm/uuid is a crypt uuid" ;;
        *) fail "0:0/dm/uuid is not a crypt uuid: $uuid" ;;
      esac
    else
      fail "0:0/dm/uuid is unreadable"
    fi
  else
    info "no 0:0 entry in $SYSFS_BLOCK"
  fi

  if [ -d "$OVERLAY_ROOT" ]; then
    # upper/0:0 is a symlink: mode 0777 is normal, only ownership matters.
    bad=$(find "$OVERLAY_ROOT" -xdev \( ! -user root -o ! -group root -o \( ! -type l -a -perm /022 \) \) -print 2>/dev/null)
    if [ -n "$bad" ]; then
      fail "non-root-owned or group/world-writable files under $OVERLAY_ROOT:"
      printf '%s\n' "$bad" | sed 's/^/       /'
    else
      pass "whole $OVERLAY_ROOT tree is root-owned and not group/world writable"
    fi
  fi

  # The overlay must keep every kernel block device visible and add only 0:0.
  expected=$({ for d in /sys/class/block/*/dev; do [ -r "$d" ] && cat "$d"; done; } | sort -u)
  actual=$(ls "$SYSFS_BLOCK" 2>/dev/null | sort -u)
  missing=$(comm -23 <(printf '%s\n' "$expected" | grep -v '^$') \
    <(printf '%s\n' "$actual" | grep -v '^$') | tr '\n' ' ')
  extras=$(comm -13 <(printf '%s\n' "$expected" | grep -v '^$') \
    <(printf '%s\n' "$actual" | grep -v '^$') | grep -vx '0:0' | tr '\n' ' ' || true)
  if [ -z "$missing" ] && [ -z "$extras" ]; then
    pass "$SYSFS_BLOCK matches kernel block devices ($(printf '%s\n' "$expected" | grep -c .) entries)"
  else
    [ -z "$missing" ] || fail "$SYSFS_BLOCK hides kernel block device(s): $missing"
    [ -z "$extras" ] || fail "$SYSFS_BLOCK has unexpected entries: $extras"
  fi
}

check_chrome() {
  local native=0 mf ov out uuid

  section "Chrome integration"
  if command -v google-chrome >/dev/null 2>&1 \
    || command -v google-chrome-stable >/dev/null 2>&1 \
    || [ -x /opt/google/chrome/google-chrome ]; then
    native=1
  fi
  if [ "$native" = 1 ]; then
    if [ -r "$NATIVE_MANIFEST" ]; then
      check_root_path "$NATIVE_MANIFEST" || true
      if grep -qF "\"path\": \"$PREFIX/bin/apihelper\"" "$NATIVE_MANIFEST"; then
        pass "native Chrome manifest points to apihelper"
      else
        fail "native Chrome manifest has the wrong path ($NATIVE_MANIFEST)"
      fi
    else
      fail "native Chrome detected but $NATIVE_MANIFEST is missing"
    fi
  else
    skip "native Chrome not detected"
  fi

  if ! command -v flatpak >/dev/null 2>&1 || ! flatpak info "$FLATPAK_APP" >/dev/null 2>&1; then
    skip "Flatpak Chrome not detected"
    return 0
  fi

  mf=$HOME/.var/app/$FLATPAK_APP/config/google-chrome/NativeMessagingHosts/$HOST_NAME.json
  if [ -r "$mf" ]; then
    if grep -qF "\"path\": \"$PREFIX/bin/apihelper\"" "$mf"; then
      pass "Flatpak Chrome manifest points to apihelper (sandbox mode)"
    elif grep -qF 'endpoint-verification-wrapper.sh' "$mf"; then
      warn "Flatpak Chrome manifest uses the --spawn wrapper"
    else
      fail "Flatpak Chrome manifest has the wrong path ($mf)"
    fi
  else
    fail "Flatpak Chrome manifest missing ($mf)"
  fi

  ov=$(flatpak override --user --show "$FLATPAK_APP" 2>/dev/null || true)
  if printf '%s\n' "$ov" | grep -qF 'org.freedesktop.Flatpak'; then
    warn "Flatpak Chrome has org.freedesktop.Flatpak (--spawn): anything in the sandbox can run host commands"
  elif printf '%s\n' "$ov" | grep -F 'filesystems=' | grep -qF "$PREFIX"; then
    pass "Flatpak Chrome has read-only access to $PREFIX"
  else
    fail "Flatpak Chrome lacks $PREFIX permission (flatpak override --user --filesystem=$PREFIX:ro $FLATPAK_APP)"
  fi

  if out=$(flatpak run --command=sh "$FLATPAK_APP" -c "cat $SYSFS_BLOCK/0:0/dm/uuid" 2>/dev/null) && [ -n "$out" ]; then
    uuid=$(printf '%s' "$out" | lowercase)
    case "$uuid" in
      crypt-*) pass "Flatpak sandbox sees $SYSFS_BLOCK/0:0 as a crypt uuid" ;;
      *) fail "Flatpak sandbox $SYSFS_BLOCK/0:0 is not a crypt uuid: $uuid" ;;
    esac
  else
    warn "could not run 'flatpak run --command=sh $FLATPAK_APP' to verify the probe inside the sandbox"
  fi
}

check_selinux() {
  local enf

  section "SELinux"
  if command -v getenforce >/dev/null 2>&1; then
    enf=$(getenforce 2>/dev/null || echo Unknown)
    if [ "$enf" = Enforcing ]; then
      pass "SELinux is enforcing (units use the /bin/sh -c wrapper)"
    else
      info "SELinux: $enf"
    fi
  else
    info "getenforce not found (SELinux not available)"
  fi
}

main() {
  local os

  os=$(. /etc/os-release 2>/dev/null && printf '%s %s' "${NAME:-unknown}" "${VERSION_ID:-}" || echo unknown)
  echo "Endpoint Verification check on $(hostname) ($os)"
  check_files
  check_device_state
  check_units
  check_sysfs_overlay
  check_chrome
  check_selinux

  echo
  echo "== Summary =="
  echo "$OK ok, $WARN warnings, $FAIL failures"
  if [ "$FAIL" -eq 0 ]; then
    echo "Everything OK."
    exit 0
  fi
  echo "Problems found."
  exit 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
