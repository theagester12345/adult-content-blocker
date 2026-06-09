#!/bin/bash
# blocker-heal: re-asserts adult-content-blocker configuration.
# Runs on boot and every minute via blocker.timer.
# If any protected file has been tampered with, it is restored.

set -u

LOG_TAG="blocker-heal"
log() { logger -t "$LOG_TAG" -- "$*"; }

# ---- Paths ----
HOSTS_FILE="/etc/hosts"
HOSTS_SNAPSHOT="/usr/local/share/blocker/hosts-snapshot"
RESOLVED_CONF="/etc/systemd/resolved.conf"
NM_CONF="/etc/NetworkManager/conf.d/99-blocker.conf"
NSSWITCH_FILE="/etc/nsswitch.conf"
SUDOERS_FILE="/etc/sudoers.d/99-blocker"
USER_CONF="/usr/local/share/blocker/user"
WATCHDOG_SCRIPT="/usr/local/sbin/blocker-watchdog"
WATCHDOG_SERVICE="/etc/systemd/system/blocker-watchdog.service"
WATCHDOG_TIMER="/etc/systemd/system/blocker-watchdog.timer"
BACKUP_DIR="/var/lib/blocker-backup"
HEAL_SCRIPT="/usr/local/sbin/blocker-heal"
SERVICE_FILE="/etc/systemd/system/blocker.service"
TIMER_FILE="/etc/systemd/system/blocker.timer"

# ---- Markers ----
HOSTS_BEGIN="# BLOCKER START - DO NOT REMOVE"
HOSTS_END="# BLOCKER END - DO NOT REMOVE"

# ---- Expected DNS ----
DNS_SERVERS="1.1.1.3 1.0.0.3 185.228.168.168 185.228.169.168"

# ---- Browser DoH policy paths ----
# Written regardless of whether the browser is installed, so policies are in
# place if the user installs the browser later.
FIREFOX_PATHS=(
    "/etc/firefox/policies/policies.json"
    "/usr/lib/firefox/distribution/policies.json"
)
CHROMIUM_FAMILY_PATHS=(
    "/etc/opt/chrome/policies/managed/blocker-policy.json"
    "/etc/chromium/policies/managed/blocker-policy.json"
    "/etc/brave/policies/managed/blocker-policy.json"
    "/etc/opt/edge/policies/managed/blocker-policy.json"
)

# ---- Helpers ----
remove_immutable() {
    local f="$1"
    [ -e "$f" ] && chattr -i "$f" 2>/dev/null || true
}

set_immutable() {
    local f="$1"
    [ -e "$f" ] && chattr +i "$f" 2>/dev/null || true
}

# ---- Heal /etc/hosts ----
heal_hosts() {
    if [ ! -f "$HOSTS_SNAPSHOT" ]; then
        log "ERROR: hosts snapshot missing at $HOSTS_SNAPSHOT"
        return 1
    fi

    local needs_heal=0

    if ! grep -qF "$HOSTS_BEGIN" "$HOSTS_FILE" 2>/dev/null; then
        needs_heal=1
    elif ! grep -qF "$HOSTS_END" "$HOSTS_FILE" 2>/dev/null; then
        needs_heal=1
    else
        # Verify the block content matches the snapshot
        local current
        current=$(sed -n "/$HOSTS_BEGIN/,/$HOSTS_END/p" "$HOSTS_FILE" | sed '1d;$d')
        if ! diff -q <(echo "$current") "$HOSTS_SNAPSHOT" >/dev/null 2>&1; then
            needs_heal=1
        fi
    fi

    if [ "$needs_heal" -eq 1 ]; then
        log "healing $HOSTS_FILE"
        remove_immutable "$HOSTS_FILE"

        local tmp
        tmp=$(mktemp)
        # Keep everything outside the markers; strip any existing block.
        awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '
            $0 == b { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$HOSTS_FILE" > "$tmp"

        {
            cat "$tmp"
            echo "$HOSTS_BEGIN"
            cat "$HOSTS_SNAPSHOT"
            echo "$HOSTS_END"
        } > "$HOSTS_FILE"

        rm -f "$tmp"
        set_immutable "$HOSTS_FILE"
    fi
}

# ---- Heal /etc/systemd/resolved.conf ----
heal_resolved() {
    local desired
    desired=$(cat <<EOF
# Managed by blocker-heal. Do not edit.
[Resolve]
DNS=$DNS_SERVERS
FallbackDNS=
DNSStubListener=yes
Domains=~.
EOF
)

    if [ ! -f "$RESOLVED_CONF" ] || ! diff -q <(echo "$desired") "$RESOLVED_CONF" >/dev/null 2>&1; then
        log "healing $RESOLVED_CONF"
        remove_immutable "$RESOLVED_CONF"
        echo "$desired" > "$RESOLVED_CONF"
        set_immutable "$RESOLVED_CONF"
        systemctl restart systemd-resolved 2>/dev/null || true
    fi
}

# ---- Heal NetworkManager override ----
heal_nm() {
    local desired
    desired=$(cat <<EOF
# Managed by blocker-heal. Do not edit.
[main]
dns=systemd-resolved
systemd-resolved=true
EOF
)

    if [ ! -f "$NM_CONF" ] || ! diff -q <(echo "$desired") "$NM_CONF" >/dev/null 2>&1; then
        log "healing $NM_CONF"
        remove_immutable "$NM_CONF"
        mkdir -p "$(dirname "$NM_CONF")"
        echo "$desired" > "$NM_CONF"
        set_immutable "$NM_CONF"
    fi
}

# ---- Heal /etc/nsswitch.conf ----
# Ensure "files" is consulted before "dns" so /etc/hosts blocks take effect.
heal_nsswitch() {
    if [ ! -f "$NSSWITCH_FILE" ]; then
        return 0
    fi

    local current_hosts_line
    current_hosts_line=$(grep -E '^hosts:' "$NSSWITCH_FILE" || true)

    # If "files" doesn't come before "dns", rewrite the line.
    if ! echo "$current_hosts_line" | grep -qE 'files.*dns'; then
        log "healing $NSSWITCH_FILE (hosts line)"
        remove_immutable "$NSSWITCH_FILE"
        sed -i.bak -E 's/^hosts:.*/hosts: files mdns4_minimal [NOTFOUND=return] dns/' "$NSSWITCH_FILE"
        rm -f "$NSSWITCH_FILE.bak"
        set_immutable "$NSSWITCH_FILE"
    fi
}

# ---- Heal browser DoH policies ----
# Forces DNS-over-HTTPS off so browser-level DNS doesn't bypass system DNS.
heal_browsers() {
    local firefox_policy
    firefox_policy=$(cat <<'EOF'
{
  "policies": {
    "DNSOverHTTPS": {
      "Enabled": false,
      "Locked": true
    }
  }
}
EOF
)

    local chromium_policy
    chromium_policy=$(cat <<'EOF'
{
  "DnsOverHttpsMode": "off",
  "DnsOverHttpsTemplates": ""
}
EOF
)

    local f
    for f in "${FIREFOX_PATHS[@]}"; do
        if [ ! -f "$f" ] || ! diff -q <(echo "$firefox_policy") "$f" >/dev/null 2>&1; then
            log "healing browser policy: $f"
            remove_immutable "$f"
            mkdir -p "$(dirname "$f")"
            echo "$firefox_policy" > "$f"
            chmod 0644 "$f"
            set_immutable "$f"
        fi
    done

    for f in "${CHROMIUM_FAMILY_PATHS[@]}"; do
        if [ ! -f "$f" ] || ! diff -q <(echo "$chromium_policy") "$f" >/dev/null 2>&1; then
            log "healing browser policy: $f"
            remove_immutable "$f"
            mkdir -p "$(dirname "$f")"
            echo "$chromium_policy" > "$f"
            chmod 0644 "$f"
            set_immutable "$f"
        fi
    done
}

# ---- Heal sudoers denial ----
# Resolves the locked-against user from env var (manual invocation) or from
# the config file written by install.sh (systemd timer invocation).
heal_sudoers() {
    local user="${BLOCKER_USER:-}"
    if [ -z "$user" ] && [ -r "$USER_CONF" ]; then
        user=$(cat "$USER_CONF")
    fi
    if [ -z "$user" ]; then
        log "ERROR: BLOCKER_USER unresolved (no env var, no $USER_CONF); skipping sudoers heal"
        return 1
    fi
    local desired
    desired=$(cat <<EOF
# Managed by blocker-heal. Do not edit.
Cmnd_Alias BLOCKER_OPS = \\
    /usr/bin/chattr [-+]i /etc/hosts, \\
    /usr/bin/chattr [-+]i /etc/hosts.*, \\
    /usr/bin/chattr [-+]i /etc/systemd/resolved.conf, \\
    /usr/bin/chattr [-+]i /etc/sudoers.d/99-blocker, \\
    /usr/bin/chattr [-+]i /usr/local/sbin/blocker-heal, \\
    /usr/bin/chattr [-+]i /etc/systemd/system/blocker.service, \\
    /usr/bin/chattr [-+]i /etc/systemd/system/blocker.timer, \\
    /usr/bin/chattr [-+]i /etc/NetworkManager/conf.d/99-blocker.conf, \\
    /usr/bin/chattr [-+]i /etc/nsswitch.conf, \\
    /usr/bin/chattr [-+]i /etc/firefox/policies/*, \\
    /usr/bin/chattr [-+]i /usr/lib/firefox/distribution/*, \\
    /usr/bin/chattr [-+]i /etc/opt/*/policies/managed/*, \\
    /usr/bin/chattr [-+]i /etc/chromium/policies/managed/*, \\
    /usr/bin/chattr [-+]i /etc/brave/policies/managed/*, \\
    /usr/bin/chattr [-+]i /usr/local/share/blocker, \\
    /usr/bin/chattr [-+]i /usr/local/share/blocker/*, \\
    /usr/bin/rm /usr/local/share/blocker/*, \\
    /usr/bin/chattr [-+]i /usr/local/sbin/blocker-watchdog, \\
    /usr/bin/chattr [-+]i /etc/systemd/system/blocker-watchdog.*, \\
    /usr/bin/chattr [-+]i /var/lib/blocker-backup, \\
    /usr/bin/chattr [-+]i /var/lib/blocker-backup/*, \\
    /usr/bin/systemctl stop blocker.*, \\
    /usr/bin/systemctl disable blocker.*, \\
    /usr/bin/systemctl mask blocker.*, \\
    /usr/bin/systemctl stop blocker-watchdog.*, \\
    /usr/bin/systemctl disable blocker-watchdog.*, \\
    /usr/bin/systemctl mask blocker-watchdog.*, \\
    /usr/bin/rm /usr/local/sbin/blocker-watchdog, \\
    /usr/bin/rm /etc/systemd/system/blocker-watchdog.*, \\
    /usr/bin/rm /var/lib/blocker-backup/*, \\
    /usr/sbin/visudo, \\
    /usr/sbin/visudo *, \\
    /usr/bin/rm /etc/sudoers.d/99-blocker, \\
    /usr/bin/rm /etc/systemd/system/blocker.*, \\
    /usr/bin/rm /usr/local/sbin/blocker-heal, \\
    /usr/bin/rm /etc/NetworkManager/conf.d/99-blocker.conf

$user ALL=(ALL) ALL, !BLOCKER_OPS
EOF
)

    if [ ! -f "$SUDOERS_FILE" ] || ! diff -q <(echo "$desired") "$SUDOERS_FILE" >/dev/null 2>&1; then
        log "healing $SUDOERS_FILE"
        remove_immutable "$SUDOERS_FILE"
        echo "$desired" > "$SUDOERS_FILE"
        chmod 0440 "$SUDOERS_FILE"
        # Validate before re-locking; if invalid, log and continue.
        if ! visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1; then
            log "ERROR: sudoers validation failed for $SUDOERS_FILE"
            return 1
        fi
        set_immutable "$SUDOERS_FILE"
    fi
}

# ---- Heal systemd units (re-enable if disabled) ----
heal_systemd() {
    if ! systemctl is-enabled blocker.timer >/dev/null 2>&1; then
        log "re-enabling blocker.timer"
        systemctl enable blocker.timer 2>/dev/null || true
    fi
    if ! systemctl is-active blocker.timer >/dev/null 2>&1; then
        log "starting blocker.timer"
        systemctl start blocker.timer 2>/dev/null || true
    fi
    if ! systemctl is-enabled blocker-watchdog.timer >/dev/null 2>&1; then
        log "re-enabling blocker-watchdog.timer"
        systemctl enable blocker-watchdog.timer 2>/dev/null || true
    fi
    if ! systemctl is-active blocker-watchdog.timer >/dev/null 2>&1; then
        log "starting blocker-watchdog.timer"
        systemctl start blocker-watchdog.timer 2>/dev/null || true
    fi
}

# ---- Heal backup files in /var/lib/blocker-backup/ ----
# These survive an uninstall attempt because the bash bypass script we shipped
# doesn't touch this directory. The watchdog restores from these.
heal_backup_files() {
    mkdir -p "$BACKUP_DIR"

    sync_backup() {
        local src="$1" dst="$2"
        if [ ! -f "$src" ]; then
            return 0
        fi
        if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
            log "syncing backup: $dst"
            remove_immutable "$dst"
            cp -f "$src" "$dst"
            chmod 0644 "$dst"
            set_immutable "$dst"
        fi
    }

    sync_backup "$HEAL_SCRIPT"       "$BACKUP_DIR/heal.sh.bak"
    sync_backup "$SERVICE_FILE"      "$BACKUP_DIR/blocker.service.bak"
    sync_backup "$TIMER_FILE"        "$BACKUP_DIR/blocker.timer.bak"
    sync_backup "$USER_CONF"         "$BACKUP_DIR/user.bak"
    sync_backup "$HOSTS_SNAPSHOT"    "$BACKUP_DIR/hosts-snapshot.bak"
}

# ---- Main ----
if [ "$(id -u)" -ne 0 ]; then
    echo "blocker-heal must run as root" >&2
    exit 1
fi

heal_hosts
heal_resolved
heal_nm
heal_nsswitch
heal_browsers
heal_sudoers
heal_backup_files
heal_systemd

exit 0
