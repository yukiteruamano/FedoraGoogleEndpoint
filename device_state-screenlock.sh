# Screen lock patch: screen lock detection for KDE, XFCE, i3 and sway, and
# DESKTOP_ENV for all supported sessions. Replaces upstream
# get_screenlock_value(), which only knew GNOME and Cinnamon. Spliced into
# device_state.sh by install.sh, so keep it POSIX sh and keep using the
# absolute tool paths device_state.sh already defines.
#
# Every branch must set SCREENLOCK_ENABLED: the script runs with "set -u" and
# the default action prints the value unconditionally.

get_kde_screenlock() {
  KREADCONFIG=
  for k in /usr/bin/kreadconfig6 /usr/bin/kreadconfig5; do
    if [ -x "$k" ]; then
      KREADCONFIG=$k
      break
    fi
  done
  if [ "$KREADCONFIG" = "" ]; then
    SCREENLOCK_ENABLED=UNKNOWN
    return
  fi
  # --default: kscreenlocker only writes values that differ from the default
  # (KDE bug 497561), so an untouched Autolock reads back empty, not true.
  case $("$KREADCONFIG" --file kscreenlockerrc --group Daemon \
           --key Autolock --default true) in
    true) SCREENLOCK_ENABLED=ENABLED ;;
    false) SCREENLOCK_ENABLED=DISABLED ;;
    *) SCREENLOCK_ENABLED=UNKNOWN ;;
  esac
}

get_xfce_screenlock() {
  if [ ! -x "$XFCONF_QUERY" ]; then
    SCREENLOCK_ENABLED=UNKNOWN
    return
  fi
  # saver on but lock off means the screen blanks and nobody has to unlock it.
  XFCE_SAVER=$("$XFCONF_QUERY" -c xfce4-screensaver -p /saver/enabled 2>/dev/null)
  XFCE_LOCK=$("$XFCONF_QUERY" -c xfce4-screensaver -p /lock/enabled 2>/dev/null)
  case "$XFCE_SAVER:$XFCE_LOCK" in
    true:true) SCREENLOCK_ENABLED=ENABLED ;;
    *false*) SCREENLOCK_ENABLED=DISABLED ;;
    *) SCREENLOCK_ENABLED=UNKNOWN ;;
  esac
}

# $1 window manager name (i3, sway), $2 its locker (i3lock, swaylock).
# A tiling WM has no lock setting, only a keybinding, so look for it.
get_wm_screenlock() {
  WM_CONFIG=
  for f in "${HOME:-}/.config/$1/config" "${HOME:-}/.$1/config"; do
    if [ -r "$f" ]; then
      WM_CONFIG=$f
      break
    fi
  done
  if [ "$WM_CONFIG" = "" ]; then
    SCREENLOCK_ENABLED=UNKNOWN
  elif "$GREP" -Eq -- "$2|xss-lock|light-locker|xscreensaver|swayidle" "$WM_CONFIG"; then
    SCREENLOCK_ENABLED=ENABLED
  else
    # No locker and no idle daemon in the config: nothing locks this session.
    SCREENLOCK_ENABLED=DISABLED
  fi
}

get_screenlock_value() {
  SESSION_SPEC=$(echo "${XDG_CURRENT_DESKTOP:-unset}""${DESKTOP_SESSION:-unset}" | "$TR" [:upper:] [:lower:])
  case "$SESSION_SPEC" in
    *cinnamon*) DESKTOP_ENV=cinnamon ;;
    *gnome*) DESKTOP_ENV=gnome ;;
    *unity*) DESKTOP_ENV=gnome ;;
    *kde*|*plasma*) DESKTOP_ENV=kde
                    get_kde_screenlock
                    return ;;
    *xfce*) DESKTOP_ENV=xfce
            get_xfce_screenlock
            return ;;
    *i3*) DESKTOP_ENV=i3
          get_wm_screenlock i3 i3lock
          return ;;
    *sway*) DESKTOP_ENV=sway
            get_wm_screenlock sway swaylock
            return ;;
    *)
      # startplasma exports KDE_FULL_SESSION; a helper spawned by Flatpak or a
      # systemd user unit can lose the XDG variables and still have this one.
      if [ "${KDE_FULL_SESSION:-}" = "true" ]; then
        DESKTOP_ENV=kde
        get_kde_screenlock
        return
      fi
      DESKTOP_ENV=
      SCREENLOCK_ENABLED=UNKNOWN
      return
      ;;
  esac

  # Try more reliable gsettings first, fall back to dconf
  LOCK_ENABLED=
  if [ -x "$GSETTINGS" ]; then
    # gsettings returns the effective state of the lock-enabled
    LOCK_ENABLED=$("$GSETTINGS" get org."$DESKTOP_ENV".desktop.screensaver lock-enabled)
  elif [ -x "$DCONF" ]; then
    # dconf returns the explicitly set value or nothing in case it has never changed
    LOCK_ENABLED=$("$DCONF" read /org/"$DESKTOP_ENV"/desktop/screensaver/lock-enabled)
    if [ "$LOCK_ENABLED" = "" ]; then
      # Implicit default value is true
      LOCK_ENABLED=true
    fi
  fi

  case "$LOCK_ENABLED" in
    true) SCREENLOCK_ENABLED=ENABLED ;;
    false) SCREENLOCK_ENABLED=DISABLED ;;
    *) SCREENLOCK_ENABLED=UNKNOWN ;;
  esac
}
