#!/bin/bash

# Make Chrome's own diskEncrypted probe report the real LUKS state on Fedora.
#
# Chrome (components/device_signals/core/common/linux/platform_utils_linux.cc,
# GetDiskEncrypted) takes major(stat("/").st_dev) and reads
# /sys/dev/block/<major>:0/dm/uuid, reporting ENABLED only when that file
# starts with "crypt-". On btrfs subvolumes (Fedora's default / and /home) and
# composefs the root device major is 0, and inside the Flatpak Chrome sandbox
# / is a tmpfs (major 0 as well), so Chrome looks for /sys/dev/block/0:0, finds
# nothing and reports DISABLED. See https://issues.chromium.org/issues/520003841
#
# This overlays /sys/dev/block with one extra symlink, 0:0, pointing to the
# dm-crypt device that backs the system, so the probe resolves the crypt uuid.
# Everything else in /sys/dev/block stays visible through the overlay. The
# overlay is only mounted when a dm-crypt device actually backs the system and
# either the root device major is 0 or Flatpak Chrome is installed; on other
# systems apply does nothing.
#
# Usage: ev-sysfs-overlay apply|remove|check

set -euo pipefail

OVERLAY_ROOT=/var/lib/endpoint-verification-overlay
SYSFS_BLOCK=/sys/dev/block
MERGED=$OVERLAY_ROOT/merged
UPPER=$OVERLAY_ROOT/upper
WORK=$OVERLAY_ROOT/work
LINK=0:0
FLATPAK_APP=com.google.Chrome

die() {
  echo "ev-sysfs-overlay: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ev-sysfs-overlay apply|remove|check

  apply   mount the /sys/dev/block overlay (root; no-op when not needed)
  remove  unmount the overlay
  check   exit 0 if Chrome's diskEncrypted probe reaches the crypt device
EOF
}

mounted_at() {
  awk -v p="$1" '$2 == p { found = 1 } END { exit !found }' /proc/mounts
}

root_major() {
  local hex
  hex=$(stat -c %t /)
  printf '%d\n' "$((16#$hex))"
}

flatpak_chrome_present() {
  local d
  if [ -d "/var/lib/flatpak/app/$FLATPAK_APP" ]; then
    return 0
  fi
  for d in /home/*/.local/share/flatpak/app/$FLATPAK_APP; do
    if [ -d "$d" ]; then
      return 0
    fi
  done
  return 1
}

# Chrome reads major(stat("/")):0, so the workaround is only needed when the
# host root major is 0 (btrfs subvolume, composefs) or when a Flatpak Chrome
# is installed (its sandbox root is always major 0).
needs_overlay() {
  if [ "$(root_major)" = 0 ]; then
    return 0
  fi
  flatpak_chrome_present
}

# Print the kernel name (dm-N) of the dm-crypt device backing the system, or
# fail when the system is not backed by dm-crypt.
crypt_backing_device() {
  local root_dev path name uuid
  for path in / /var /etc /home /sysroot; do
    root_dev=$(awk -v path="$path" '$2 == path { print $1; exit }' /proc/mounts)
    case "$root_dev" in
      /dev/*) ;;
      *) continue ;;
    esac
    # -s lists the device and the devices it is stacked on (LVM on LUKS, ...).
    name=$(lsblk -sln -o KNAME,TYPE "$root_dev" 2>/dev/null \
      | awk '$2 == "crypt" { print $1; exit }' || true)
    [ -n "$name" ] || continue
    [ -r "/sys/class/block/$name/dm/uuid" ] || continue
    uuid=$(tr 'A-Z' 'a-z' < "/sys/class/block/$name/dm/uuid")
    case "$uuid" in
      crypt-*)
        printf '%s\n' "$name"
        return 0
        ;;
    esac
  done
  return 1
}

probe_ok() {
  local uuid
  [ -r "/sys/dev/block/$LINK/dm/uuid" ] || return 1
  uuid=$(tr 'A-Z' 'a-z' < "/sys/dev/block/$LINK/dm/uuid")
  case "$uuid" in
    crypt-*) return 0 ;;
    *) return 1 ;;
  esac
}

apply() {
  local crypt
  [ "$(id -u)" -eq 0 ] || die "apply must run as root"
  if mounted_at "$SYSFS_BLOCK"; then
    echo "overlay already mounted on $SYSFS_BLOCK"
    return 0
  fi
  if ! crypt=$(crypt_backing_device); then
    echo "no dm-crypt device backs the system; nothing to do"
    return 0
  fi
  if ! needs_overlay; then
    echo "root device major is $(root_major) and no Flatpak Chrome; Chrome's probe works natively"
    return 0
  fi
  mkdir -p "$UPPER" "$WORK" "$MERGED"
  rm -f "$UPPER/$LINK"
  ln -s "../../devices/virtual/block/$crypt" "$UPPER/$LINK"
  mount -t overlay overlay \
    -o "lowerdir=$SYSFS_BLOCK,upperdir=$UPPER,workdir=$WORK" "$MERGED"
  if ! mount --bind "$MERGED" "$SYSFS_BLOCK"; then
    umount "$MERGED"
    die "failed to bind $MERGED over $SYSFS_BLOCK"
  fi
  if ! probe_ok; then
    umount "$SYSFS_BLOCK" || true
    umount "$MERGED" || true
    die "overlay does not resolve $SYSFS_BLOCK/$LINK/dm/uuid to a crypt device"
  fi
  echo "overlay mounted on $SYSFS_BLOCK: $LINK -> $crypt"
}

remove() {
  [ "$(id -u)" -eq 0 ] || die "remove must run as root"
  if mounted_at "$SYSFS_BLOCK"; then
    umount "$SYSFS_BLOCK"
    echo "unmounted overlay from $SYSFS_BLOCK"
  else
    echo "no overlay mounted on $SYSFS_BLOCK"
  fi
  if mounted_at "$MERGED"; then
    umount "$MERGED"
  fi
}

check() {
  local crypt major
  if ! crypt=$(crypt_backing_device); then
    echo "no dm-crypt device backs the system; nothing needed"
    return 0
  fi
  if mounted_at "$SYSFS_BLOCK" && probe_ok; then
    echo "ENABLED via $SYSFS_BLOCK/$LINK ($crypt)"
    return 0
  fi
  major=$(root_major)
  if [ "$major" != 0 ] && ! flatpak_chrome_present; then
    echo "ENABLED natively (root device major $major)"
    return 0
  fi
  echo "DISABLED: Chrome reads $SYSFS_BLOCK/$major:0/dm/uuid, which does not resolve to $crypt; as root run: ev-sysfs-overlay apply"
  return 1
}

case "${1:-}" in
  apply) apply ;;
  remove) remove ;;
  check) check ;;
  -h | --help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
