# adult-content-blocker

A small set of bash scripts that block adult content on Ubuntu in a way that's
**deliberately annoying to undo**. Built for personal self-control, not as a
security product.

If you've ever wished your computer had a "are you really sure" speed bump in
front of porn sites — this is that speed bump.

---

## What this is honestly

**This is friction, not a wall.**

If you have your root password and an hour, you can unblock anything. The point
is that during a moment of weakness you're unlikely to spend that hour, so the
urge passes. Think of it like locking junk food in a safe with a 10-minute
timer — the lock is symbolic, the delay is the actual mechanism.

If you need a _real_ wall (court-ordered monitoring, accountability for
recovery from addiction, etc.), use a service that lives outside your machine:

- **[NextDNS](https://nextdns.io)** with an accountability partner holding the password
- **[Covenant Eyes](https://covenanteyes.com)** / **[Accountable2You](https://accountable2you.com)** for reporting
- A managed Chromebook / iOS device whose admin password you don't hold

This tool is for the much more common case: you want self-imposed friction.

---

## Limitations — read before installing

This is plain bash. Anyone with sudo, an internet connection, and 30 minutes
can bypass it. Specifically:

1. **Boot-time access can defeat it.** This tool does not lock your
   bootloader. Someone with physical access to the machine has paths to undo
   it. If that's a concern for you, lock GRUB and your BIOS yourself before
   installing.

2. **Mainstream browsers are handled, fringe browsers are not.** The installer
   writes locked enterprise policy files for Firefox, Chrome, Chromium, Brave,
   and Edge that force DNS-over-HTTPS off. Other browsers (LibreWolf, Vivaldi,
   Opera, etc.) may still route DNS through their own DoH resolver and bypass
   the system DNS we configure. Stick to the mainstream browsers for the
   blocker to bite.

3. **VPN clients bypass this entirely.** Any consumer VPN routes DNS through
   its own resolver. Don't install one and expect the blocker to keep working.

4. **Alternative browsers may bypass system DNS.** Some browsers ship their
   own resolver. Stick to your normal browser with DoH disabled.

5. **The blocklist is a snapshot, not a feed.** ~50,000 domains captured at
   install time. Sites added to public blocklists after that point are not
   covered.

6. **The sudoers denials are friction, not security.** They will discourage a
   casual attempt. They will not stop someone determined and technical. The
   real persistence comes from the self-healing service that re-applies
   configuration every minute.

If you read all of that and still want self-imposed friction: read on.

---

## What gets installed

| File                                           | Purpose                                                                     |
| ---------------------------------------------- | --------------------------------------------------------------------------- |
| `/etc/hosts`                                   | ~50k adult domains pointed at `0.0.0.0`                                     |
| `/etc/systemd/resolved.conf`                   | DNS set to Cloudflare Family + CleanBrowsing Family                         |
| `/etc/NetworkManager/conf.d/99-blocker.conf`   | NetworkManager defers DNS to systemd-resolved (prevents per-Wifi override)  |
| `/etc/nsswitch.conf`                           | Ensures `files` is consulted before `dns`                                   |
| `/etc/sudoers.d/99-blocker`                    | Denies a list of sudo commands that would touch the above                   |
| `/etc/firefox/policies/policies.json` + others | Enterprise policies disabling DoH in Firefox, Chrome, Chromium, Brave, Edge |
| `/usr/local/sbin/blocker-heal`                 | Self-healing script                                                         |
| `/etc/systemd/system/blocker.{service,timer}`  | Runs the primary healer on boot + every minute                              |
| `/usr/local/sbin/blocker-watchdog`             | Secondary heal pipeline that restores the primary if it has been removed    |
| `/etc/systemd/system/blocker-watchdog.{service,timer}` | Runs the watchdog every minute, offset 30s from the primary timer   |
| `/var/lib/blocker-backup/`                     | Source-of-truth copies of heal infrastructure for watchdog restore          |
| `/usr/local/share/blocker/hosts-snapshot`      | The blocklist snapshot                                                      |

All marked **immutable** with `chattr +i` after the `--lock` step.

DNS providers used (free, no signup):

- Cloudflare for Families: `1.1.1.3`, `1.0.0.3`
- CleanBrowsing Family: `185.228.168.168`, `185.228.169.168`

Blocklist source: [StevenBlack/hosts](https://github.com/StevenBlack/hosts)
(porn-only variant, ~50k domains, snapshotted at install time).

---

## Installation

Tested on Ubuntu 24.04 and 25.10. Should work on any systemd-based Debian
derivative.

```bash
git clone https://github.com/theagester12345/adult-content-blocker.git
cd adult-content-blocker
```

### Step 1 — Test mode (reversible)

```bash
sudo bash install.sh --test
```

This applies all configuration but **does not** set immutability or sudoers
denials. You can undo this step freely.

Verify blocking works:

```bash
getent hosts pornhub.com    # should return 0.0.0.0 (blocked)
getent hosts google.com     # should return a real IP
```

Then in your browser, try a known adult site (it should fail to load) and a
normal site (should work). **Restart your browser** so it picks up the new
DoH enterprise policy.

If anything's not blocking correctly, undo and investigate:

```bash
sudo systemctl disable --now blocker.timer
sudo sed -i '/# BLOCKER START/,/# BLOCKER END/d' /etc/hosts
# edit /etc/systemd/resolved.conf back to defaults
sudo systemctl restart systemd-resolved
```

### Step 2 — Lock (hard to undo)

Once you've verified test mode works:

```bash
sudo bash install.sh --lock
```

This adds `chattr +i` on the protected files and installs the sudoers denials.
From here, undoing requires deliberate, multi-step effort. That's the point.

### Status check

```bash
sudo bash install.sh --status
```

Shows which files are locked and whether the timer is running.

---

## How the self-healing works

Two systemd timers fire each minute, offset 30s apart:

1. **Primary heal** — `/usr/local/sbin/blocker-heal` checks each protected
   file. If content has changed or `chattr +i` has been removed, it rewrites
   the file and re-applies `+i`.
2. **Watchdog** — `/usr/local/sbin/blocker-watchdog` checks whether the
   primary heal *itself* still exists. If the primary script, systemd units,
   or user config have been deleted (e.g., by an uninstall attempt), the
   watchdog restores them from `/var/lib/blocker-backup/` and re-enables the
   primary timer.

This redundancy matters: removing the primary infrastructure with a one-shot
script visibly "wins" for ~60 seconds, then everything comes back. Defeating
both pipelines requires reading the source to find the watchdog paths and
killing them surgically — deliberate work, not impulse.

---

## Uninstalling

Removal is possible but **deliberately not documented step-by-step here.** That
omission is intentional, not an oversight. The scripts themselves are short
and readable — anyone with the skill and sustained motivation to reverse the
lock can read them and work out the steps. That barrier is the point: it
filters out impulse decisions while still allowing a genuine, considered
removal.

If you're staring at this section right now, take a beat first and ask:
_is this the moment I actually want to remove the friction, or is this just a
moment?_ If it's the latter, close the tab. The urge passes.

---

## Security notes for contributors

- This tool runs as root and modifies system files. **Read every line before
  trusting it.** It's bash — there's nothing hidden.
- All the scripts together are <500 lines. You can audit them in 15 minutes.
- No network calls except the blocklist download at install time
  (from `raw.githubusercontent.com/StevenBlack/hosts`).

If you find a real bug or weakness, please open an issue.

---

## License

MIT — see [LICENSE](LICENSE). No warranty. Use at your own risk.
