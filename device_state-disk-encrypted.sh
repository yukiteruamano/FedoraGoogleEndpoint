# shellcheck disable=SC2016,SC2034  # spliced into device_state.sh
# Fedora patch: replace upstream get_disk_encrypted(). Upstream derives the
# root device major from stat / and looks it up in lsblk; on btrfs, Fedora's
# default root filesystem, the device major is 0, so it reports UNKNOWN.
# Instead read a block device backing the system from /proc/mounts and ask
# lsblk -s whether that device or any parent is dm-crypt. On Fedora Atomic
# with composefs / is not a block device, so fall back to /var, /etc, etc.
# Spliced into device_state.sh by install.sh, so keep it POSIX sh and use the
# absolute tool paths device_state.sh already defines.

get_disk_encrypted() {
  ROOT_DEV=
  for ROOT_PATH in / /var /etc /home /sysroot; do
    ROOT_DEV=$("$AWK" -v path="$ROOT_PATH" '$2 == path { print $1; exit }' /proc/mounts)
    case "$ROOT_DEV" in
      /dev/*) break ;;
      *) ROOT_DEV= ;;
    esac
  done
  if [ "$ROOT_DEV" = "" ]; then
    DISK_ENCRYPTED=UNKNOWN
    return
  fi
  # -s lists the device and the devices it is stacked on (LVM on LUKS, ...).
  ROOT_TYPES=$("$LSBLK" -sln -o TYPE "$ROOT_DEV" 2>/dev/null)
  case "$ROOT_TYPES" in
    *crypt*) DISK_ENCRYPTED=ENABLED ;;
    '') DISK_ENCRYPTED=UNKNOWN ;;
    *) DISK_ENCRYPTED=DISABLED ;;
  esac
}
