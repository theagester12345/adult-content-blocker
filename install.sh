#!/bin/bash
# install.sh - Adult content blocker installer.
#
# Usage:
#   sudo bash install.sh --test   # Apply config WITHOUT immutability/sudoers lock.
#                                 # Use this first to verify blocking works.
#   sudo bash install.sh --lock   # Final step. Adds chattr +i and sudoers
#                                 # denials. Hard to undo without recovery mode.
#   sudo bash install.sh --status # Show current state.
#
# Run --test first, verify, then --lock.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BLOCKLIST_URL="https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn-only/hosts"
SHARE_DIR="/usr/local/share/blocker"
HOSTS_SNAPSHOT="$SHARE_DIR/hosts-snapshot"
USER_CONF="$SHARE_DIR/user"
HEAL_SCRIPT="/usr/local/sbin/blocker-heal"
SERVICE_FILE="/etc/systemd/system/blocker.service"
TIMER_FILE="/etc/systemd/system/blocker.timer"
WATCHDOG_SCRIPT="/usr/local/sbin/blocker-watchdog"
WATCHDOG_SERVICE="/etc/systemd/system/blocker-watchdog.service"
WATCHDOG_TIMER="/etc/systemd/system/blocker-watchdog.timer"
BACKUP_DIR="/var/lib/blocker-backup"

PROTECTED_FILES=(
    "/etc/hosts"
    "/etc/systemd/resolved.conf"
    "/etc/NetworkManager/conf.d/99-blocker.conf"
    "/etc/nsswitch.conf"
    "/etc/sudoers.d/99-blocker"
    "$HEAL_SCRIPT"
    "$SERVICE_FILE"
    "$TIMER_FILE"
    "$HOSTS_SNAPSHOT"
    "$USER_CONF"
    "$WATCHDOG_SCRIPT"
    "$WATCHDOG_SERVICE"
    "$WATCHDOG_TIMER"
    "$BACKUP_DIR/heal.sh.bak"
    "$BACKUP_DIR/blocker.service.bak"
    "$BACKUP_DIR/blocker.timer.bak"
    "$BACKUP_DIR/user.bak"
    "$BACKUP_DIR/hosts-snapshot.bak"
    # Browser DoH policies (created by heal.sh)
    "/etc/firefox/policies/policies.json"
    "/usr/lib/firefox/distribution/policies.json"
    "/etc/opt/chrome/policies/managed/blocker-policy.json"
    "/etc/chromium/policies/managed/blocker-policy.json"
    "/etc/brave/policies/managed/blocker-policy.json"
    "/etc/opt/edge/policies/managed/blocker-policy.json"
)

c_green() { printf '\033[32m%s\033[0m\n' "$*"; }
c_yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
step() { printf '\n\033[1;36m==>\033[0m %s\n' "$*"; }

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        c_red "This script must be run as root: sudo bash install.sh ..."
        exit 1
    fi
}

usage() {
    sed -n '2,12p' "$0"
    exit 1
}

# ---- Pre-flight checks ----
preflight() {
    step "Pre-flight checks"

    if ! command -v systemctl >/dev/null; then
        c_red "systemctl not found — this script requires systemd."
        exit 1
    fi
    if ! systemctl is-active systemd-resolved >/dev/null 2>&1; then
        c_yellow "systemd-resolved is not active. Will enable it."
    fi
    if ! command -v chattr >/dev/null; then
        c_red "chattr not found. Install e2fsprogs: apt install e2fsprogs"
        exit 1
    fi
    if ! command -v curl >/dev/null && ! command -v wget >/dev/null; then
        c_red "Need curl or wget to fetch blocklist."
        exit 1
    fi

    # Detect the non-root user this is being run for (sudo invoker).
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        BLOCKER_USER="$SUDO_USER"
    else
        BLOCKER_USER="ag24"
    fi
    c_green "Blocker will be locked against user: $BLOCKER_USER"
}

# ---- Fetch blocklist snapshot ----
fetch_blocklist() {
    step "Fetching blocklist snapshot"

    mkdir -p "$SHARE_DIR"

    if [ -s "$HOSTS_SNAPSHOT" ]; then
        c_green "Snapshot already exists at $HOSTS_SNAPSHOT — keeping it."
        return
    fi

    local tmp
    tmp=$(mktemp)
    if command -v curl >/dev/null; then
        curl -fsSL "$BLOCKLIST_URL" -o "$tmp" || {
            c_red "Failed to fetch blocklist from $BLOCKLIST_URL"
            rm -f "$tmp"
            exit 1
        }
    else
        wget -q "$BLOCKLIST_URL" -O "$tmp" || {
            c_red "Failed to fetch blocklist from $BLOCKLIST_URL"
            rm -f "$tmp"
            exit 1
        }
    fi

    # Strip everything that isn't a "0.0.0.0 hostname" line (drop comments,
    # blank lines, README header). Keeps the snapshot lean and easy to diff.
    grep -E '^0\.0\.0\.0 [^ ]+' "$tmp" > "$HOSTS_SNAPSHOT"
    rm -f "$tmp"

    local count
    count=$(wc -l < "$HOSTS_SNAPSHOT")
    c_green "Snapshot saved: $count domains -> $HOSTS_SNAPSHOT"
}

# ---- Install heal script + systemd units ----
install_scripts() {
    step "Installing heal script and systemd units"

    # Lift any existing immutability on install destinations so that re-running
    # --test or --lock after a prior lock can overwrite them. SHARE_DIR and
    # BACKUP_DIR are parent dirs that get locked separately; unlock explicitly.
    chattr -i "$SHARE_DIR" 2>/dev/null || true
    chattr -i "$BACKUP_DIR" 2>/dev/null || true
    for f in "${PROTECTED_FILES[@]}"; do
        [ -e "$f" ] && chattr -i "$f" 2>/dev/null || true
    done

    # Heal script
    install -m 0755 "$SCRIPT_DIR/heal.sh" "$HEAL_SCRIPT"
    c_green "Installed $HEAL_SCRIPT"

    # Persist the locked-against user so heal.sh can find it under systemd.
    mkdir -p "$SHARE_DIR"
    echo "$BLOCKER_USER" > "$USER_CONF"
    chmod 0644 "$USER_CONF"
    c_green "Recorded locked-against user: $BLOCKER_USER -> $USER_CONF"

    # systemd units (primary)
    install -m 0644 "$SCRIPT_DIR/blocker.service" "$SERVICE_FILE"
    install -m 0644 "$SCRIPT_DIR/blocker.timer" "$TIMER_FILE"
    c_green "Installed $SERVICE_FILE and $TIMER_FILE"

    # Watchdog (secondary heal pipeline; differently named so glob bypass misses it)
    install -m 0755 "$SCRIPT_DIR/watchdog.sh" "$WATCHDOG_SCRIPT"
    install -m 0644 "$SCRIPT_DIR/blocker-watchdog.service" "$WATCHDOG_SERVICE"
    install -m 0644 "$SCRIPT_DIR/blocker-watchdog.timer" "$WATCHDOG_TIMER"
    c_green "Installed $WATCHDOG_SCRIPT and watchdog units"

    # Seed backup directory with source-of-truth copies for the watchdog to restore from
    mkdir -p "$BACKUP_DIR"
    install -m 0644 "$SCRIPT_DIR/heal.sh"               "$BACKUP_DIR/heal.sh.bak"
    install -m 0644 "$SCRIPT_DIR/blocker.service"       "$BACKUP_DIR/blocker.service.bak"
    install -m 0644 "$SCRIPT_DIR/blocker.timer"         "$BACKUP_DIR/blocker.timer.bak"
    install -m 0644 "$USER_CONF"                        "$BACKUP_DIR/user.bak"
    [ -f "$HOSTS_SNAPSHOT" ] && install -m 0644 "$HOSTS_SNAPSHOT" "$BACKUP_DIR/hosts-snapshot.bak"
    c_green "Seeded backup directory $BACKUP_DIR"

    systemctl daemon-reload
    systemctl enable --now systemd-resolved >/dev/null 2>&1 || true
    systemctl enable blocker.timer >/dev/null
    systemctl enable blocker-watchdog.timer >/dev/null
    c_green "Enabled blocker.timer and blocker-watchdog.timer"
}

# ---- Apply config (delegates to heal.sh) ----
apply_config() {
    step "Applying configuration via heal.sh"

    # Temporarily lift any existing immutability so heal can write.
    for f in "${PROTECTED_FILES[@]}"; do
        [ -e "$f" ] && chattr -i "$f" 2>/dev/null || true
    done

    BLOCKER_USER="$BLOCKER_USER" "$HEAL_SCRIPT"

    systemctl start blocker.timer
    systemctl start blocker-watchdog.timer
    c_green "Configuration applied and both timers started."
}

# ---- Verify ----
verify() {
    step "Verifying"

    if systemctl is-active blocker.timer >/dev/null; then
        c_green "blocker.timer is active"
    else
        c_red "blocker.timer is NOT active"
    fi

    if grep -qF "# BLOCKER START" /etc/hosts; then
        local n
        n=$(sed -n '/# BLOCKER START/,/# BLOCKER END/p' /etc/hosts | wc -l)
        c_green "/etc/hosts contains blocker section (~$n lines)"
    else
        c_red "/etc/hosts does NOT contain blocker section"
    fi

    if grep -q "^DNS=" /etc/systemd/resolved.conf; then
        c_green "DNS configured: $(grep '^DNS=' /etc/systemd/resolved.conf)"
    else
        c_red "DNS not configured in resolved.conf"
    fi

    echo
    c_yellow "Test in your browser:"
    echo "  - https://www.pornhub.com   (should fail)"
    echo "  - https://www.google.com    (should work)"
    echo
    c_yellow "Or from CLI:"
    echo "  getent hosts pornhub.com    (should return 0.0.0.0 or NXDOMAIN)"
    echo "  getent hosts google.com     (should return a real IP)"
}

# ---- Lock (chattr +i on files; sudoers already in place from heal) ----
do_lock() {
    step "LOCKING DOWN (chattr +i)"
    c_yellow "After this step, undoing the blocker requires recovery-mode boot."
    c_yellow "Sleeping 5 seconds — Ctrl+C to abort."
    sleep 5

    for f in "${PROTECTED_FILES[@]}"; do
        if [ -e "$f" ]; then
            chattr +i "$f" 2>/dev/null && c_green "  +i $f" || c_red "  failed: $f"
        else
            c_red "  missing: $f"
        fi
    done

    # Also protect the share and backup directories themselves
    chattr +i "$SHARE_DIR" 2>/dev/null || true
    chattr +i "$BACKUP_DIR" 2>/dev/null || true

    c_green "Lock complete."
}

# ---- Status ----
do_status() {
    step "Current status"

    echo "Files and their immutability:"
    for f in "${PROTECTED_FILES[@]}"; do
        if [ -e "$f" ]; then
            local attrs
            attrs=$(lsattr -d "$f" 2>/dev/null | awk '{print $1}' || echo "?")
            if [[ "$attrs" == *i* ]]; then
                c_green "  [LOCKED]   $f"
            else
                c_yellow "  [unlocked] $f"
            fi
        else
            c_red "  [MISSING]  $f"
        fi
    done

    echo
    echo "Timer status:"
    systemctl status blocker.timer --no-pager 2>/dev/null | head -5 || true

    echo
    echo "DNS lookup test:"
    getent hosts pornhub.com 2>&1 | head -1 || echo "  (no result — likely blocked)"
}

# ---- Main ----
case "${1:-}" in
    --test)
        require_root
        preflight
        fetch_blocklist
        install_scripts
        apply_config
        verify
        echo
        c_yellow "Test mode complete. NOT yet locked."
        c_yellow "Verify blocking works in your browser, then run:"
        c_yellow "  sudo bash install.sh --lock"
        ;;
    --lock)
        require_root
        preflight
        # Idempotent: run the full install path so --lock works whether or
        # not --test was run first.
        fetch_blocklist
        install_scripts
        apply_config
        do_lock
        verify
        echo
        c_green "Blocker is now locked."
        c_green "Self-healing timer will re-assert config every minute."
        ;;
    --status)
        require_root
        do_status
        ;;
    *)
        usage
        ;;
esac
