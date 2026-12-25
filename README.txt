============================================================
 Watchdog - README
============================================================

Watchdog is a self-contained Windows monitoring tool. It watches
services, processes, ports, websites, TLS certificates, and (if
you're on a Hyper-V host) services/processes inside your VMs -
and emails you when something goes down, with the option to try
restarting it automatically.

Everything is configured through the GUI. You never need to edit
the script by hand.


------------------------------------------------------------
1. INSTALLING
------------------------------------------------------------

Run Install-Watchdog.bat and accept the UAC prompt. It will:

  - Create C:\Watchdog
  - Put Watchdog.ps1, Run-Watchdog.bat and Uninstall-Watchdog.bat
    inside it
  - Add a "Watchdog" shortcut to your Desktop
  - Launch Watchdog for the first time

After that, use the Desktop shortcut (or C:\Watchdog\Run-Watchdog.bat)
to open it again whenever you want.


------------------------------------------------------------
2. WHAT YOU CAN MONITOR
------------------------------------------------------------

On the "Monitored Items" tab, click Add... and choose a type:

  Windows Service       - checks if a named service is Running
  Process               - checks if a named .exe is running
  TCP Port              - checks if a host:port accepts connections
  HTTP(S) URL           - checks a URL returns the status code you expect
  TLS Certificate       - checks a site's certificate expiry date
  Ping                  - checks a device answers on the network
  Disk Space            - warns when a drive is filling up
  VM Service (Hyper-V)  - checks a service INSIDE a Hyper-V guest VM
                          (hidden by default - see EXPERIMENTAL SETTINGS below)
  VM Process (Hyper-V)  - checks a process INSIDE a Hyper-V guest VM
                          (hidden by default - see EXPERIMENTAL SETTINGS below)
  VM State (Hyper-V)    - checks whether the VM itself is powered on
                          (no guest credentials needed - this one's a
                          host-level check). Can auto-start it if off.
  Backup Drive Rotation - tracks how long since a rotating USB backup
                          drive was last swapped (see below)

TEST BEFORE YOU SAVE - the Add/Edit item dialog has a "Test this check"
button. It runs the check once against whatever you've typed, without
saving, so a mistyped service name or wrong drive letter shows up
immediately instead of at the first scheduled check.

KEYBOARD SHORTCUTS - Ctrl+N adds an item, F5 checks everything now,
Ctrl+F jumps to the filter box, Enter accepts a dialog, Esc cancels.

THE LOG TAB - entries are colour-coded (red for failures, green for
recoveries, amber for warnings). There's a filter box, a Copy button, an
Open log file button, and a "Follow new entries" toggle so it stops
scrolling you to the bottom while you're reading. The filter searches
the last 500 lines of the log file.

EXPERIMENTAL SETTINGS - on the General tab, "Experimental Settings..."
opens a small dialog with a toggle for VM Service / VM Process
monitoring. These two are hidden from the "Monitor type" list by
default because they're more complex than everything else (guest
credentials, the guest OS needing to be reachable over PowerShell
Direct, etc.) - turn the toggle on if you actually need to monitor
something inside a VM's guest OS. VM State (just checking if a VM is
powered on) is simple enough that it's always available regardless of
this setting. If you already have a VM Service/Process item saved, it
stays fully working and editable even if you later turn this off -
the toggle only affects what's offered for NEW items.

Each item has its own check interval (how often it's tested) - a
critical service can be checked every 15 seconds while a slow-moving
certificate check only needs to run once a day.

Service and Process items (including the VM versions) can also
auto-restart themselves when found down, up to a configurable
number of attempts.

BACKUP DRIVE ROTATION - if you rotate USB backup drives on a schedule
(e.g. swap to a different drive every week and take the old one
offsite), this type tracks how long it's been since a swap was last
detected, and emails you if it's overdue.

  - Point it at a drive letter (e.g. E:). For this to work well, every
    rotation drive should be set to mount at that SAME letter - do
    this once via Disk Management > right-click the drive > Change
    Drive Letter and Paths. That way "E:" always means "whichever
    backup drive is currently connected", regardless of which
    physical drive that is.
  - Set "Expected rotation every (days)" (e.g. 7 for weekly) and
    "Treat as seriously overdue after (days)" (e.g. 10) - you get an
    amber warning email at the first threshold and a red critical
    email at the second.
  - Watchdog detects a rotation automatically: either the drive going
    offline and a drive reconnecting, or - if a swap happens faster
    than the check interval - the drive's volume serial number
    changing while it stayed connected the whole time. Either way,
    the countdown resets and you don't have to tell it anything.
  - Once rotated, you get a green "ROTATED" email confirming it's
    resolved (only if it had actually been overdue - a drive rotated
    on schedule every week generates no emails at all, which is the
    point).


WEBSITES can also be checked for a piece of text that must be on the page
(catches a site that answers but shows an error), can ignore certificate
errors (internal sites with a self-signed certificate), and can warn you
when they get slow. The slow warning also works for ports and ping.


------------------------------------------------------------
3. HOW ALERTING WORKS
------------------------------------------------------------

For each item you set:

  - "Consecutive failures before emailing" - e.g. 3 means it won't
    email you over a single blip; it waits for 3 failed checks in
    a row first.

  - "Re-notify while still down" - how often to remind you if the
    problem hasn't been fixed. The defaults are deliberately
    different depending on type:

      * Most types default to 0 (email once, then stay quiet until
        it recovers). Re-notifying every few minutes for an outage
        that's already been reported would just be noise.

      * TLS Certificate items default to 10080 minutes (once a
        week), because a cert can sit in its "expiring soon" window
        for weeks - you want an occasional nudge, not 48 emails a day.

    You can change either default per item any time.

  - "Email me when it comes back online" - sends a separate
    recovery email (worded as UP, or RENEWED for certificates)
    the moment it's healthy again, so you know it's resolved
    without having to go check.

Email subjects are formatted as "STATUS: Name" (e.g. "DOWN: PaperCut
Print Service") so the important part is visible even when your
phone truncates the subject line. The app name and machine name
appear in the SENDER instead, so they don't eat subject space.

MAINTENANCE MODE - use it before planned work (tray menu, or the web
page). Checks carry on, but alerts and auto-restarts are held until it
ends by itself. Single items can be snoozed from the web page.

STARTUP GRACE PERIOD - on the General tab, "Startup grace period
(minutes)" (default 10) holds back alert emails and auto-restart
actions for that long after a genuine Windows reboot - useful if
you're monitoring things that take a minute or two to come up after
the host itself finishes booting (a Hyper-V VM, a locally-hosted app
that starts a bit after Windows does). Checks and the dashboard keep
working normally during this window; only the outbound emails/restart
attempts are paused, and the Log tab notes when something was held
back. It's measured from the actual system boot time, not from when
Watchdog itself started, so restarting Watchdog mid-day for an
unrelated reason (a config change, a crash) never suppresses
anything. Set it to 0 to turn this off entirely.


------------------------------------------------------------
4. EMAIL SETUP
------------------------------------------------------------

On the Email tab, fill in your SMTP server, port, username and
password, From/To addresses, then click Send Test Email.

If authentication fails on Outlook/Office 365/Gmail, it's almost
always because the account needs an APP PASSWORD instead of your
normal login password (this is required once two-step verification
is turned on). Check your email provider's account security settings
for "app passwords".

Your SMTP password is stored encrypted (Windows DPAPI), not in
plain text.


------------------------------------------------------------
5. RUNNING AT STARTUP (BEFORE YOU EVEN LOG IN)
------------------------------------------------------------

On the General tab, click "Install Startup Task". This:

  - Registers a Scheduled Task that runs Watchdog at every Windows
    boot, as the SYSTEM account, whether or not anyone is logged in.
  - Needs no password - SYSTEM has none, so unlike a task tied to
    your own account, this one is completely unaffected if you ever
    change your Windows password later.
  - Runs "headless" in that mode - no visible window or tray icon -
    but checks, restarts, and emails all still work normally.

Use "Remove Startup Task" to undo this without uninstalling anything
else.


------------------------------------------------------------
6. OPENING WATCHDOG WHILE THE STARTUP TASK IS RUNNING
------------------------------------------------------------

Only ONE running copy of Watchdog is ever allowed to actually check
items and send emails at a time - this stops you getting duplicate
alerts if you open the GUI while the startup task is already
monitoring in the background.

If you open Watchdog and the startup task already owns monitoring,
the window still opens normally. It shows live results from the
background copy, and you can view and edit everything:

  - The footer says "Live view - the background task is doing the
    monitoring"
  - "Check now" asks the background copy to check straight away
  - No checks or emails are sent from the window itself

If the background copy ever stops, the window takes over within a few
minutes, and the startup task restarts the background copy.

Any changes you Save are picked up automatically by the running
background instance within a few seconds - you don't need to do
anything else. This is expected behaviour, not a bug.


------------------------------------------------------------
7. WHERE YOUR DATA LIVES
------------------------------------------------------------

  C:\Watchdog\                       the app itself
  %ProgramData%\Watchdog\config.json your settings (or %AppData%\Watchdog
                                      if ProgramData isn't writable)
  ...\Watchdog\watchdog.log          activity/error log (auto-rotates
                                      past 5MB, keeps the last 3)
  ...\Watchdog\state.json            current status, open outages and the
                                      backup-drive countdown, so a
                                      restart doesn't reset them
  ...\Watchdog\history.json          90 days of uptime and past outages
  ...\Watchdog\backups\              automatic timestamped config
                                      backups (last 10 kept) - if you
                                      ever make a bad edit and Save,
                                      you can restore an earlier one
                                      from here

The ProgramData folder is locked to Administrators and SYSTEM, because
it holds saved passwords. Other users can't open it.

Use "Export Config" / "Import Config" on the General tab to copy
your setup to another machine (passwords are excluded from exports
for security - re-enter them after importing).


------------------------------------------------------------
8. THE WEB PAGE
------------------------------------------------------------

The whole of Watchdog in a browser: dashboard, outage history, log, and
adding, editing, testing and restarting items.

  1. On the server, open  https://localhost:9843
     (or General tab > Open web page).
  2. The browser warns about the certificate, because Watchdog made its
     own. That's expected - choose Advanced > Continue.
  3. Sign in with a Windows account that is an administrator on that
     server. There is no separate Watchdog password.

TO OPEN IT FROM OTHER COMPUTERS - General tab > Web page > tick "Allow
other computers to open it" > Save settings. This also opens the port in
Windows Firewall (domain and private networks). Then browse to
https://SERVERNAME:9843

WHO CAN DO WHAT
  - Administrators on the server: everything.
  - "Extra group with full control": same, for a group you name, such as
    DOMAIN\8447_ITS. Treat this like server admin rights - these people
    can restart services and choose programs that run as SYSTEM.
  - "Group that can look but not change": dashboard, history and log only.

Every change made from the web page is logged with the person's name.

NO CERTIFICATE WARNING - install your own certificate in the computer's
Personal store and put its thumbprint in the web page's Settings.

NOT OPENING? The status line in General > Web page gives the reason.


------------------------------------------------------------
9. UNINSTALLING
------------------------------------------------------------

You can run it straight from C:\Watchdog - it copies itself out of the
folder first.

  1. Double-click Uninstall-Watchdog.bat
  2. Accept the UAC prompt
  3. Type YES when asked to confirm (it will not proceed otherwise)

It will then:

  - Stop any running Watchdog process (GUI or background)
  - Remove the scheduled tasks and the "run at login" entry
  - Remove the web page's certificate and firewall rule
  - Remove the Desktop shortcut
  - Delete C:\Watchdog entirely
  - Delete saved settings and logs from ProgramData/AppData

Nothing of Watchdog will be left on the machine afterwards.


------------------------------------------------------------
10. TROUBLESHOOTING
------------------------------------------------------------

  - Check the Log tab inside Watchdog, or %ProgramData%\Watchdog\watchdog.log,
    for the exact error behind any failure (email, restart, or
    startup task issues all log a plain-English reason there).

  - "Test Email" failing: see section 4 above (app passwords).

  - Startup task not appearing: open Task Scheduler and look for a
    task named "Watchdog" at the top level of the library (press
    F5 to refresh - it doesn't auto-update).

  - Hyper-V VM checks failing: the VM must be running, and the
    guest username/password must be a real account INSIDE that VM
    (not an account on the host).
