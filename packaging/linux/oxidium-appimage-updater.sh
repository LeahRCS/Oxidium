#!/bin/sh
# Oxidium AppImage update bridge.
#
# Horizon-Free is the upstream release clock. CI converts each launcher@X.Y.Z
# release into a tested Oxidium build and publishes it in LeahRCS/Oxidium.
# Installed AppImages update from that converted release, never from a raw
# upstream binary: replacing the launcher with an unmodified Horizon-Free
# executable would discard Oxidium's source-level overlay.
set -u

SELF="${APPIMAGE:-}"
BIN="${OXIDIUM_LAUNCHER_BIN:-}"
SKIP="${OXIDIUM_SKIP_UPDATE:-0}"
# Environment overrides exist only for isolated tests. AppRun strips
# OXIDIUM_UPDATE_TEST_MODE, so a normal launch cannot be redirected to a
# different repository, API, asset or download origin through the environment.
ASSET="oxidium-linux-x86_64.AppImage"
REPO="LeahRCS/Oxidium"
API="https://api.github.com/repos/$REPO/releases?per_page=20"
BASE_OVERRIDE=""
CHECK_INTERVAL=21600
if [ "${OXIDIUM_UPDATE_TEST_MODE:-0}" = 1 ]; then
  ASSET="${OXIDIUM_APPIMAGE_ASSET:-$ASSET}"
  REPO="${OXIDIUM_UPDATE_REPO:-$REPO}"
  API="${OXIDIUM_UPDATE_API:-$API}"
  BASE_OVERRIDE="${OXIDIUM_UPDATE_BASE_URL:-}"
  CHECK_INTERVAL="${OXIDIUM_UPDATE_CHECK_INTERVAL:-$CHECK_INTERVAL}"
fi

log_dir=""
if [ -n "${XDG_STATE_HOME:-}" ]; then
  log_dir="$XDG_STATE_HOME/oxidium"
elif [ -n "${HOME:-}" ]; then
  log_dir="$HOME/.local/state/oxidium"
fi
if [ -n "$log_dir" ]; then
  mkdir -p "$log_dir" 2>/dev/null || true
fi
LOG="${log_dir:+$log_dir/appimage-update.log}"
if [ "${OXIDIUM_UPDATE_TEST_MODE:-0}" = 1 ] && [ -n "${OXIDIUM_UPDATE_LOG:-}" ]; then
  LOG="$OXIDIUM_UPDATE_LOG"
fi

log() {
  line="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf 'unknown-time') $*"
  printf '%s\n' "Oxidium updater: $*" >&2
  if [ -n "$LOG" ]; then printf '%s\n' "$line" >>"$LOG" 2>/dev/null || true; fi
}

cleanup=""
unlock=""
finish() {
  [ -z "$cleanup" ] || rm -rf "$cleanup" 2>/dev/null || true
  [ -z "$unlock" ] || rm -rf "$unlock" 2>/dev/null || true
}
trap finish 0 HUP INT TERM

# This script is the AppRun entry point: every path that does not install an
# update ends by exec-ing the embedded launcher, and a successful update
# execs the new AppImage. AppRun never resumes afterwards, so the old
# launcher cannot relaunch after the new one exits.
launch_bin() {
  finish
  trap - 0 HUP INT TERM
  if [ -n "$BIN" ] && [ -x "$BIN" ]; then
    exec "$BIN" "$@"
  fi
  exit 0
}

# The launcher itself handles these without needing a network check.
case "${1:-}" in
  --version|-V|--help|-h|desktop-entry) launch_bin "$@" ;;
esac

[ "$SKIP" != 1 ] || launch_bin "$@"
[ -n "$SELF" ] || launch_bin "$@"
[ -n "$BIN" ] || exit 0
[ -f "$SELF" ] || launch_bin "$@"
[ -w "$SELF" ] || { log "AppImage is read-only; update skipped: $SELF"; launch_bin "$@"; }

for tool in curl sha256sum sed awk grep tr chmod cp mv mkdir rm dirname head cat date stat readlink; do
  command -v "$tool" >/dev/null 2>&1 || { log "$tool is unavailable; update skipped"; launch_bin "$@"; }
done

# Replace the real file behind a symlink, not the link itself, so desktop and
# GearLever integrations that point at the link keep working after an update.
if [ -L "$SELF" ]; then
  resolved="$(readlink -f "$SELF" 2>/dev/null || true)"
  if [ -n "$resolved" ] && [ -f "$resolved" ]; then SELF="$resolved"; fi
fi

# A directory lock works without flock and disappears after a normal exit.
unlock="${SELF}.update.lock"
if ! mkdir "$unlock" 2>/dev/null; then
  owner="$(cat "$unlock/pid" 2>/dev/null || true)"
  stale=0
  case "$owner" in
    ''|*[!0-9]*)
      # Crash between mkdir and writing the pid leaves an ownerless lock.
      # Only reclaim it once it is old enough that no live updater can
      # still be in that window.
      lock_mtime="$(stat -c %Y "$unlock" 2>/dev/null || printf 0)"
      now="$(date +%s 2>/dev/null || printf 0)"
      if [ "$lock_mtime" -gt 0 ] && [ $((now - lock_mtime)) -gt 60 ]; then stale=1; fi
      ;;
    *)
      kill -0 "$owner" 2>/dev/null || stale=1
      ;;
  esac
  recovered=0
  if [ "$stale" = 1 ]; then
    # Rename first: only one recoverer wins the mv, so nobody deletes a
    # fresh lock another process just created.
    trash="${unlock}.stale.$$"
    if mv "$unlock" "$trash" 2>/dev/null; then
      rm -rf "$trash" 2>/dev/null || true
      if mkdir "$unlock" 2>/dev/null; then recovered=1; fi
    fi
  fi
  if [ "$recovered" != 1 ]; then
    log "another updater owns $unlock; update skipped"
    unlock=""
    launch_bin "$@"
  fi
fi
printf '%s\n' "$" >"$unlock/pid" 2>/dev/null || true

CURRENT="$("$BIN" --version 2>/dev/null | sed -n 's/^horizon-launcher[[:space:]]\+//p' | head -n1)"
[ -n "$CURRENT" ] || { log "could not read the embedded launcher version"; launch_bin "$@"; }

# Check at most once per interval instead of on every launch: the check is
# synchronous, and unauthenticated GitHub API calls are rate-limited.
if [ -n "$log_dir" ] && [ "${OXIDIUM_FORCE_UPDATE_CHECK:-0}" != 1 ]; then
  stamp="$log_dir/last-update-check"
  now="$(date +%s 2>/dev/null || printf 0)"
  last="$(cat "$stamp" 2>/dev/null || printf 0)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$now" -gt 0 ] && [ $((now - last)) -lt "$CHECK_INTERVAL" ]; then
    launch_bin "$@"
  fi
  printf '%s\n' "$now" >"$stamp" 2>/dev/null || true
fi

# List releases and take the newest launcher tag; releases/latest would stall
# the channel forever if the newest release were ever something else.
META="$(curl -fsSL --connect-timeout 8 --max-time 20 \
  -H 'Accept: application/vnd.github+json' "$API" 2>/dev/null || true)"
TAG="$(printf '%s' "$META" | tr ',' '\n' \
  | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
  | grep -E '^launcher(@|-v)' | head -n1)"
case "$TAG" in
  launcher@*) LATEST=${TAG#launcher@} ;;
  launcher-v*) LATEST=${TAG#launcher-v} ;;
  *) LATEST="" ;;
esac

[ -n "$LATEST" ] || { log "release metadata did not contain a launcher tag; keeping $CURRENT"; launch_bin "$@"; }

# Mirror releases are semver today. Never replace a newer/dev build with an older public release.
version_newer() {
  awk -v candidate="$1" -v current="$2" 'BEGIN {
    sub(/-.*/, "", candidate); sub(/-.*/, "", current);
    nc=split(candidate, c, "."); no=split(current, o, ".");
    n=(nc>no?nc:no);
    for (i=1; i<=n; i++) {
      cv=(i<=nc ? c[i]+0 : 0); ov=(i<=no ? o[i]+0 : 0);
      if (cv>ov) exit 0;
      if (cv<ov) exit 1;
    }
    exit 1;
  }'
}
version_newer "$LATEST" "$CURRENT" || launch_bin "$@"

base="${BASE_OVERRIDE:-https://github.com/$REPO/releases/download/$TAG}"
dir="$(dirname "$SELF")"
cleanup="$dir/.oxidium-update.$$"
rm -rf "$cleanup" 2>/dev/null || true
mkdir "$cleanup" || { log "cannot create update staging directory beside AppImage"; launch_bin "$@"; }

candidate="$cleanup/$ASSET"
sums="$cleanup/SHA256SUMS"

log "updating $CURRENT -> $LATEST from $REPO"
if ! curl -fL --retry 2 --connect-timeout 10 --max-time 300 "$base/$ASSET" -o "$candidate"; then
  log "could not download $ASSET; keeping $CURRENT"
  launch_bin "$@"
fi
if ! curl -fL --retry 2 --connect-timeout 10 --max-time 60 "$base/SHA256SUMS" -o "$sums"; then
  log "could not download SHA256SUMS; keeping $CURRENT"
  launch_bin "$@"
fi

expected="$(awk -v asset="$ASSET" '$2 == asset || $2 == ("*" asset) { print $1; exit }' "$sums")"
[ -n "$expected" ] || { log "SHA256SUMS has no entry for $ASSET"; launch_bin "$@"; }
actual="$(sha256sum "$candidate" | awk '{print $1}')"
[ "$actual" = "$expected" ] || { log "checksum mismatch for $ASSET"; launch_bin "$@"; }

chmod 755 "$candidate" 2>/dev/null || true
# The candidate is never executed before installation: running unverified
# code to ask its version would defeat the checksum. CI verifies the
# packaged version before publishing the release this downloads from.
if [ ! -s "$candidate" ]; then
  log "downloaded candidate is empty; keeping $CURRENT"
  launch_bin "$@"
fi

backup="${SELF}.previous"
backup_tmp="${backup}.tmp.$$"
if ! cp -p "$SELF" "$backup_tmp" 2>/dev/null; then
  log "could not create rollback copy; keeping $CURRENT"
  launch_bin "$@"
fi
if ! mv -f "$backup_tmp" "$backup"; then
  rm -f "$backup_tmp" 2>/dev/null || true
  log "could not commit rollback copy; keeping $CURRENT"
  launch_bin "$@"
fi

# Candidate is staged beside the target, so rename is atomic on the same filesystem.
target_tmp="${SELF}.new.$$"
if ! mv -f "$candidate" "$target_tmp" || ! mv -f "$target_tmp" "$SELF"; then
  rm -f "$target_tmp" 2>/dev/null || true
  if [ -f "$backup" ]; then cp -p "$backup" "$SELF" 2>/dev/null || true; fi
  log "atomic replacement failed; restored the previous AppImage"
  launch_bin "$@"
fi
chmod 755 "$SELF" 2>/dev/null || true
log "installed $LATEST; rollback copy: $backup"

# Keep the exact path (important for GearLever and .desktop integrations) and restart.
trap - 0 HUP INT TERM
rm -rf "$cleanup" 2>/dev/null || true
rm -rf "$unlock" 2>/dev/null || true
cleanup=""
unlock=""
OXIDIUM_SKIP_UPDATE=1 HORIZON_LAUNCHER_NO_SELF_UPDATE=1 exec "$SELF" "$@"

# exec only returns when the new image cannot start. Restore the backup immediately.
if [ -f "$backup" ]; then
  cp -p "$backup" "$SELF" 2>/dev/null || true
  chmod 755 "$SELF" 2>/dev/null || true
  log "new AppImage failed to start; rollback restored"
  OXIDIUM_SKIP_UPDATE=1 HORIZON_LAUNCHER_NO_SELF_UPDATE=1 exec "$SELF" "$@"
fi
exit 1
