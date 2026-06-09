#!/bin/bash
# blocker-watchdog: secondary heal pipeline.
#
# Runs on a separate systemd timer with a non-blocker.* name so simple
# "systemctl disable --now blocker.*" globs miss it. If the primary heal
# infrastructure has been removed (e.g., by an uninstall attempt), this
# script restores it from /var/lib/blocker-backup/ and re-enables the
# primary timer. Then it invokes the primary heal.

set -u

LOG_TAG="blocker-watchdog"
log() { logger -t "$LOG_TAG" -- "$*"; }

BACKUP_DIR="/var/lib/blocker-backup"
PRIMARY_HEAL="/usr/local/sbin/blocker-heal"
SERVICE_FILE="/etc/systemd/system/blocker.service"
TIMER_FILE="/etc/systemd/system/blocker.timer"
SHARE_DIR="/usr/local/share/blocker"
USER_CONF="$SHARE_DIR/user"
HOSTS_SNAPSHOT="$SHARE_DIR/hosts-snapshot"

remove_immutable() { [ -e "$1" ] && chattr -i "$1" 2>/dev/null || true; }
set_immutable()    { [ -e "$1" ] && chattr +i "$1" 2>/dev/null || true; }

restored=0

restore_if_missing() {
    local target="$1" backup="$2" mode="$3"
    if [ ! -f "$target" ] && [ -f "$backup" ]; then
        log "restoring $target from backup"
        remove_immutable "$target"
        mkdir -p "$(dirname "$target")"
        install -m "$mode" "$backup" "$target"
        restored=1
    fi
}

# Ensure share dir exists (bypass may have deleted it)
if [ ! -d "$SHARE_DIR" ]; then
    remove_immutable "$SHARE_DIR"
    mkdir -p "$SHARE_DIR"
fi

restore_if_missing "$PRIMARY_HEAL"    "$BACKUP_DIR/heal.sh.bak"          0755
restore_if_missing "$SERVICE_FILE"    "$BACKUP_DIR/blocker.service.bak"  0644
restore_if_missing "$TIMER_FILE"      "$BACKUP_DIR/blocker.timer.bak"    0644
restore_if_missing "$USER_CONF"       "$BACKUP_DIR/user.bak"             0644
restore_if_missing "$HOSTS_SNAPSHOT"  "$BACKUP_DIR/hosts-snapshot.bak"   0644

if [ "$restored" -eq 1 ]; then
    systemctl daemon-reload
    systemctl enable blocker.timer 2>/dev/null || true
    systemctl start blocker.timer 2>/dev/null || true
    log "primary infrastructure restored; primary heal re-enabled"
fi

# Run primary heal (it does its own restore of /etc/hosts, DNS, browser
# policies, sudoers, etc.). BLOCKER_USER is read by primary heal from the
# user conf file if env var is unset.
if [ -x "$PRIMARY_HEAL" ]; then
    "$PRIMARY_HEAL"
fi

exit 0
