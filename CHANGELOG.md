# Changelog

All notable changes to Watchdog are recorded here.

## [7.0] - 2026-12-25

Built from 5.0. Numbered 7.0 because a separate 6.x build with master/worker servers exists; its workers are **not** part of this version.

### Added
- Web page with full control: dashboard, outage history, log, item editor, settings. HTTPS, Windows sign-in, view-only group.
- Ping and Disk Space monitors. Website checks can require text on the page, ignore certificate errors, and warn when slow.
- Maintenance mode, per-item snooze, 90 days of uptime and outage history.
- `tools/Build-Installer.ps1`.

### Fixed - alerts that were lost or wrong
- Grouped alerts (digest) never sent: a PowerShell error discarded them.
- The backup-drive countdown restarted from zero on every reboot.
- An alert still being sent when its item recovered silenced the next outage, and its recovery email was skipped.
- Expiring to EXPIRED, and overdue to CRITICAL, did not send a new email.
- Recovery and restart emails were lost if the mail server was down at that moment.
- The daily summary reported dozens "DOWN" when one item was down, could send twice after a restart, and was skipped if the server was off at that hour.
- Editing an item in the "config only" window ran checks there and sent duplicate alerts.
- An open window could stop the startup task from monitoring after a restart.
- A planned restart could be reported as unexpected.
- A single dropped connection could report a certificate as down until the next day.

### Fixed - everything else
- Hovering over a row no longer changes how its text looks.
- The Filter box was off the edge of the window; rows and headings were cramped.
- The window froze while a slow check ran.
- Settings changed by the background copy were never picked up by an open window.
- A damaged config loaded as empty and was then overwritten. The latest backup is used instead.
- Disabled items without saved state caused an error.
- Closing to the tray blocked Windows from shutting down.
- An outage wrote a log line at every check.

### Security
- `C:\Watchdog` kept Windows' default folder permissions, which can let ordinary users change files there, although it runs as SYSTEM. It is now locked to administrators, and so is the settings folder.
- "Run as" passwords were left in exported configs (encrypted). They are removed now.
- Names and error text are escaped in emails.

## [5.0] — 2026

Initial public/version-controlled release.

### Monitoring
- Monitor types: Windows Service, Process, TCP Port, HTTP(S) URL, TLS Certificate, Hyper-V VM State, Hyper-V VM Service/Process (experimental), and Backup Drive Rotation.
- Per-item check intervals, auto-restart with a max-attempt cap, and a "run as user" override for process restarts.
- Backup Drive Rotation with automatic swap detection (disconnect/reconnect **or** volume-serial change) and two-tier warning/critical overdue thresholds.

### Alerting
- HTML, colour-coded emails; `STATUS: Name` subject lines; recovery emails with downtime duration; optional daily heartbeat digest; test-email button.
- Alert batching/digest mode.
- Per-item "consecutive failures before emailing" and "re-notify while still down".

### Reliability (audit fixes rolled into 5.0)
- TLS 1.2 now set **inside** the background send runspace (runspaces don't inherit `ServicePointManager.SecurityProtocol`).
- Headless monitor loop hardened: each outbound stage wrapped in try/catch so one failure can't kill the loop silently.
- GUI scheduler tick guarded per-item and on tail calls.
- Config saves made atomic (temp file + `Move-Item`) so a headless reload never reads a half-written file.

### Platform
- Self-contained `Install-Watchdog.bat` (base64-embedded script + launcher + uninstaller).
- Headless SYSTEM scheduled-task startup, single-instance mutex lock, DPAPI-encrypted secrets, log rotation, live config reload.
