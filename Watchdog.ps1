#Requires -Version 5.1
<#
.SYNOPSIS
    Watchdog - A polished tray-based watchdog for Windows services, processes,
    TCP ports, ping, disk space, HTTP(S) endpoints and TLS certificate expiry.

.DESCRIPTION
    Everything is configured through the GUI or the built-in web page - no script
    editing required.

      * Watch: Windows Services, Processes, TCP Ports, HTTP(S) URLs, TLS Certificates,
        or services/processes INSIDE Hyper-V guest VMs (via PowerShell Direct - no network).
      * Per-item check interval (each thing can be polled at its own cadence).
      * Auto-restart failed Services/Processes (with a configurable attempt cap).
      * Email after N consecutive failed checks (e.g. "email on the 3rd failure").
      * "Back online" recovery emails + tray notifications when something comes back.
      * TLS certificate monitoring: warns you a configurable number of days before a
        certificate expires (defaults to 60 days / ~2 months).
      * Re-notify cadence so you're reminded while something is still down.
      * Tray icon reflects overall health (green / amber / red) with balloon alerts.
      * Per-item uptime % and last response time, tracked over time and shown on the
        dashboard and in alert/heartbeat emails.
      * Config auto-backups (last 10 kept in a "backups" subfolder) and automatic log
        rotation (archives watchdog.log past 5MB, keeps the last 3 archives).

    Passwords are stored encrypted with Windows DPAPI, scoped to this machine. The folder
    below is locked to Administrators and SYSTEM.

    Config + rolling log live under:
        %ProgramData%\Watchdog\   (falls back to %APPDATA% if not writable)

.NOTES
    Run:  powershell.exe -ExecutionPolicy Bypass -File .\Watchdog.ps1

    Two startup options on the General tab:
      * "Run at my Windows login" - scheduled task; starts with a visible tray when YOU log in.
      * "Install Startup Task" - copies the script to C:\Watchdog and registers a
        Scheduled Task (trigger: At startup) that runs it as SYSTEM - no password
        needed, and unaffected if your account password ever changes. Runs headless
        via -Headless (no visible tray) - alerting, auto-restart and cert checks all
        still run. Reconfigure from the GUI and Save; the background instance reloads
        config automatically. Must be run from a saved .ps1 file (not pasted into a
        console) since the task needs a real file path to launch.

    SMTP passwords are DPAPI-encrypted at LocalMachine scope so the same encrypted
    blob works whether the app runs as you, a service account, or SYSTEM on this box.
#>

param(
    [switch]$Headless,      # run the monitoring engine with no GUI (used by the boot task)
    [switch]$InstallTask,    # internal: elevated install routine
    [switch]$Cleanup         # internal: used by the uninstaller to remove tasks, firewall rule and certificate
)

# Remember where this script lives (empty if it was pasted into a console instead of run as a file)
$script:SelfPath    = $PSCommandPath
$script:InstallDir  = "C:\Watchdog"
$script:DeployedPs1 = Join-Path $script:InstallDir "Watchdog.ps1"

# Watchdog controls services and writes to a folder only administrators can open, so a
# window started without admin rights asks for them once instead of half-working.
if (-not $Headless -and -not $InstallTask -and -not $Cleanup -and $script:SelfPath) {
    $me = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $me.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        try { Start-Process -FilePath "powershell.exe" -Verb RunAs -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$($script:SelfPath)`"" } catch { }
        exit
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Security

if (-not $Headless) {
    [System.Windows.Forms.Application]::EnableVisualStyles()
    [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
    # An unexpected error in a button goes to the log rather than closing the app.
    [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
    [System.Windows.Forms.Application]::add_ThreadException({ param($s,$e) try { Write-Log "Window error: $($e.Exception.Message)" } catch { } })
}

# Offer TLS 1.0 to 1.2 and let each server pick the newest it supports. 1.2 is what mail
# servers and websites use; the older two are only for checking old devices such as printers.
# TLS 1.3 is left out on purpose: switching it on where Windows doesn't fully support it
# (Server 2019 and earlier) makes connections fail.
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]'Tls,Tls11,Tls12'
[System.Net.ServicePointManager]::DefaultConnectionLimit = 20

# ==================================================================
#  Theme / palette
# ==================================================================
$script:Theme = @{
    HeaderBg   = [System.Drawing.Color]::FromArgb(33, 37, 43)
    HeaderText = [System.Drawing.Color]::White
    Green      = [System.Drawing.Color]::FromArgb(46, 204, 113)
    Amber      = [System.Drawing.Color]::FromArgb(230, 160, 20)
    Red        = [System.Drawing.Color]::FromArgb(231, 76, 60)
    Gray       = [System.Drawing.Color]::FromArgb(140, 146, 155)
    Panel      = [System.Drawing.Color]::FromArgb(246, 247, 249)
    Text       = [System.Drawing.Color]::FromArgb(40, 44, 52)
    CardBorder = [System.Drawing.Color]::FromArgb(224, 227, 231)
    TextMuted  = [System.Drawing.Color]::FromArgb(140, 146, 155)
    HeaderBg2    = [System.Drawing.Color]::FromArgb(22, 26, 33)
    HeaderSubtle = [System.Drawing.Color]::FromArgb(124, 131, 141)
    TabStripBg   = [System.Drawing.Color]::FromArgb(30, 35, 43)
    FooterBg     = [System.Drawing.Color]::FromArgb(22, 26, 33)
    FooterText   = [System.Drawing.Color]::FromArgb(124, 131, 141)
    Accent       = [System.Drawing.Color]::FromArgb(55, 138, 221)
    RowHairline  = [System.Drawing.Color]::FromArgb(237, 239, 242)
}
$script:BaseFont   = New-Object System.Drawing.Font("Segoe UI", 9)
$script:BoldFont   = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$script:HeaderFont = New-Object System.Drawing.Font("Segoe UI Semibold", 14, [System.Drawing.FontStyle]::Bold)
$script:MicroFont  = New-Object System.Drawing.Font("Segoe UI", 7.5, [System.Drawing.FontStyle]::Bold)
$script:MetricFont = New-Object System.Drawing.Font("Segoe UI Semibold", 15, [System.Drawing.FontStyle]::Bold)
$script:AppVersion = "7.0"

# ==================================================================
#  Paths
# ==================================================================
$script:ConfigDir = Join-Path $env:ProgramData "Watchdog"
try {
    if (-not (Test-Path $script:ConfigDir)) { New-Item -ItemType Directory -Path $script:ConfigDir -Force -ErrorAction Stop | Out-Null }
    $t = Join-Path $script:ConfigDir "_wdtest.tmp"
    Set-Content -Path $t -Value "x" -ErrorAction Stop
    Remove-Item $t -Force -ErrorAction SilentlyContinue
} catch {
    $script:ConfigDir = Join-Path $env:APPDATA "Watchdog"
    if (-not (Test-Path $script:ConfigDir)) { New-Item -ItemType Directory -Path $script:ConfigDir -Force | Out-Null }
}
$script:ConfigPath = Join-Path $script:ConfigDir "config.json"
$script:LogPath    = Join-Path $script:ConfigDir "watchdog.log"
# The config holds passwords any program on this machine could decrypt, and the paths of
# programs Watchdog starts as SYSTEM. By default every user can read ProgramData, so lock
# this folder to Administrators and SYSTEM (once - skipped if it is already locked).
try {
    if ($script:ConfigDir -like "$env:ProgramData*" -and -not (Get-Acl -LiteralPath $script:ConfigDir).AreAccessRulesProtected) {
        & "$env:SystemRoot\System32\icacls.exe" $script:ConfigDir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" /Q 2>&1 | Out-Null
    }
} catch { }

# ==================================================================
#  Global state
# ==================================================================
$script:General = [ordered]@{
    SchedulerResolutionSec = 5
    MinimizeToTrayOnClose  = $true
    StartMinimized         = $false
    RunAtStartup           = $false
    ShowBalloonTips        = $true
    DailyHeartbeat         = $false
    HeartbeatHour          = 8
    InstanceName           = ""
    StartupGraceMinutes    = 10
    ExperimentalFeaturesEnabled = $false
    AlertBatchWindowSec = 0
    RestartNotifyMode = "Off"        # Off | UnexpectedOnly | All
    LastReportedBootTime = ""        # persisted so a given boot is only ever reported once
    WebEnabled        = $true        # web page on; this machine only until WebAllowRemote is set
    WebAllowRemote    = $false
    WebPort           = 9843
    WebAdminGroup     = ""           # extra group(s) with full control, ; separated
    WebViewerGroup    = ""           # group(s) that can look but not change
    WebCertThumbprint = ""           # blank = self-signed
}
$script:Email = [ordered]@{
    SmtpServer        = ""
    SmtpPort          = 587
    UseSSL            = $true
    Username          = ""
    EncryptedPassword = ""
    From              = ""
    To                = ""
    SubjectPrefix     = ""
}
$script:Items     = New-Object System.Collections.ArrayList
$script:ItemState = @{}
$script:UI        = @{}
$script:Icons     = @{}
$script:IsPaused  = $false

# Only ONE running instance (headless boot task, or a manually-opened GUI) should ever
# actually poll items and send emails at a time - otherwise, opening the GUI while the
# boot task is already running makes every alert fire twice. A machine-wide named Mutex
# decides who "owns" monitoring; whoever loses the race still gets a usable window, just
# without its own checks/alerts, so config changes can be made safely at any time.
$script:MonitorMutexName    = "Global\WatchdogMonitorLock"
$script:MonitorMutex        = $null
$script:IsPrimaryInstance   = $true

# True if this process now owns monitoring. Ownership is really held (not just "the name
# existed"), so when the owner exits or crashes Windows frees it and the next one can take
# over. Before, an open settings window could stop the boot task from ever starting again.
function Test-AcquireMonitorLock {
    try {
        if (-not $script:MonitorMutex) { $script:MonitorMutex = New-Object System.Threading.Mutex($false, $script:MonitorMutexName) }
        try { $script:IsPrimaryInstance = $script:MonitorMutex.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $script:IsPrimaryInstance = $true }   # previous owner crashed; it's ours now
    } catch [System.UnauthorizedAccessException] {
        $script:IsPrimaryInstance = $false     # it exists and belongs to SYSTEM or another admin: someone is monitoring
    } catch {
        # If the lock can't be used at all, monitor anyway - silence is the worse failure.
        $script:IsPrimaryInstance = $true
    }
    return $script:IsPrimaryInstance
}

# ==================================================================
#  Item schema / normalization
# ==================================================================
function Get-Prop { param($Obj, [string]$Name, $Default)
    if ($null -ne $Obj -and ($Obj.PSObject.Properties.Name -contains $Name) -and $null -ne $Obj.$Name) { return $Obj.$Name }
    return $Default
}

function Normalize-Item { param($Src)
    $typeVal = Get-Prop $Src 'Type' 'Service'
    # Default re-notify: 0 (send once, don't repeat) for everything except a TLS
    # certificate warning (once a week - it has months of runway) or an overdue
    # backup drive rotation (once a day - more urgent, someone needs to act on it).
    # This only kicks in when the field is genuinely absent from the source (e.g. an
    # old config or a manually-edited import); the item editor sets an explicit value
    # for anything created through the GUI.
    $renotifyDefault = switch ($typeVal) { 'Cert' { 10080 } 'BackupDrive' { 1440 } 'Disk' { 1440 } default { 0 } }
    # Default check interval: local Service/Process/Port checks are essentially free,
    # so they default fast; a TLS check does a real handshake and cert expiry only
    # ever changes months at a time, so it defaults to once a day; Hyper-V VM checks
    # open a real PowerShell Direct session each time, so they get a longer default too;
    # a backup drive presence check is cheap but doesn't need to be constant either.
    $intervalDefault = switch ($typeVal) {
        'Service'     { 30 }
        'Process'     { 30 }
        'Port'        { 60 }
        'Cert'        { 86400 }
        'VMService'   { 120 }
        'VMProcess'   { 120 }
        'VMState'     { 30 }
        'BackupDrive' { 300 }
        'Disk'        { 300 }
        default       { 60 }   # Url, Ping and anything unrecognized
    }
    # Default failures-before-emailing: a daily/periodic check like Cert or BackupDrive
    # already IS the "confirmation" - waiting for several more consecutive failures on
    # top of that would just delay reporting something that's genuinely overdue.
    $failuresDefault = if ($typeVal -eq 'Cert' -or $typeVal -eq 'BackupDrive') { 1 } else { 3 }
    # Numbers are clamped to what the editors allow, so a hand-edited or imported file can't
    # crash the item editor or set a check to run every 0 seconds.
    [PSCustomObject]@{
        Id                  = "$(Get-Prop $Src 'Id' ([guid]::NewGuid().ToString()))"
        Name                = "$(Get-Prop $Src 'Name' 'Unnamed')"
        Type                = "$typeVal"
        Target              = "$(Get-Prop $Src 'Target' '')"
        ExePath             = "$(Get-Prop $Src 'ExePath' '')"
        Arguments           = "$(Get-Prop $Src 'Arguments' '')"
        WorkingDirectory    = "$(Get-Prop $Src 'WorkingDirectory' '')"
        HostName            = "$(Get-Prop $Src 'HostName' 'localhost')"
        Port                = ConvertTo-IntInRange (Get-Prop $Src 'Port' 443) 443 1 65535
        Url                 = "$(Get-Prop $Src 'Url' '')"
        ExpectedStatusCode  = ConvertTo-IntInRange (Get-Prop $Src 'ExpectedStatusCode' 200) 200 100 599
        TimeoutSeconds      = ConvertTo-IntInRange (Get-Prop $Src 'TimeoutSeconds' 10) 10 1 120
        UrlContains         = "$(Get-Prop $Src 'UrlContains' '')"
        IgnoreCertErrors    = [bool](Get-Prop $Src 'IgnoreCertErrors' $false)
        WarnResponseMs      = ConvertTo-IntInRange (Get-Prop $Src 'WarnResponseMs' 0) 0 0 60000
        CertWarnDays        = ConvertTo-IntInRange (Get-Prop $Src 'CertWarnDays' 60) 60 1 730
        DiskWarnPct         = ConvertTo-IntInRange (Get-Prop $Src 'DiskWarnPct' 15) 15 1 99
        DiskCritPct         = ConvertTo-IntInRange (Get-Prop $Src 'DiskCritPct' 5) 5 0 98
        CheckIntervalSec    = ConvertTo-IntInRange (Get-Prop $Src 'CheckIntervalSec' $intervalDefault) $intervalDefault 5 86400
        Enabled             = [bool](Get-Prop $Src 'Enabled' $true)
        AutoRestart         = [bool](Get-Prop $Src 'AutoRestart' $false)
        RestartAttempts     = ConvertTo-IntInRange (Get-Prop $Src 'RestartAttempts' 3) 3 0 50
        FailuresBeforeEmail = ConvertTo-IntInRange (Get-Prop $Src 'FailuresBeforeEmail' $failuresDefault) $failuresDefault 1 100
        RenotifyMinutes     = ConvertTo-IntInRange (Get-Prop $Src 'RenotifyMinutes' $renotifyDefault) $renotifyDefault 0 10080
        SendRecoveryEmail   = [bool](Get-Prop $Src 'SendRecoveryEmail' $true)
        VMName              = "$(Get-Prop $Src 'VMName' '')"
        VMUsername          = "$(Get-Prop $Src 'VMUsername' '')"
        EncryptedVMPassword = "$(Get-Prop $Src 'EncryptedVMPassword' '')"
        RunAsUser              = "$(Get-Prop $Src 'RunAsUser' '')"
        EncryptedRunAsPassword = "$(Get-Prop $Src 'EncryptedRunAsPassword' '')"
        WarnAfterDays          = ConvertTo-IntInRange (Get-Prop $Src 'WarnAfterDays' 7) 7 1 365
        AlertAfterDays         = ConvertTo-IntInRange (Get-Prop $Src 'AlertAfterDays' 10) 10 1 365
    }
}

function Ensure-ItemState { param($Item)
    if (-not $script:ItemState.ContainsKey($Item.Id)) {
        $script:ItemState[$Item.Id] = @{
            ConsecutiveFailures  = 0
            RestartAttemptsMade  = 0
            EmailSentForIncident = $false
            LastEmailSentTime    = $null
            LastStatus           = "Unknown"
            LastChecked          = $null
            LastMessage          = ""
            NextCheckTime        = Get-Date
            CertDaysLeft         = $null
            TotalChecks          = 0
            TotalAvailable       = 0     # checks that were Up or Warning (i.e. not Down)
            LastResponseMs       = $null
            DownSince            = $null
            LastSendAttemptTime  = $null
            LastRotationTime     = $null   # backup drive: when a swap was last detected
            DriveWasPresent      = $null   # backup drive: presence at the previous check
            LastDriveSerial      = ""      # backup drive: volume serial at the previous check
            DriveLastSeen        = $null   # backup drive: when it was last connected
            LastRenderedStatus   = $null   # dashboard-only: used to flash a row once on status change
            ConsecutiveWarnings  = 0
            SnoozeUntil          = $null   # alerts for just this item are held until then
            DownDetail           = ""      # reason given at the last failed check
            LastDownLogged       = $null
            HoldLogged           = ""      # so "holding off" is logged once per incident, not every check
            Samples              = New-Object 'System.Collections.Generic.List[int]'   # recent response times
        }
    }
}

# ==================================================================
#  Small shared helpers
# ==================================================================
# Item names, error messages and URLs all end up inside HTML emails. Encoding them here
# means a "<" in an exception message can't swallow the rest of the table.
function ConvertTo-HtmlText { param($Text) return [System.Net.WebUtility]::HtmlEncode("$Text") }

function ConvertTo-IntInRange { param($Value, [int]$Default, [int]$Min, [int]$Max)
    $n = 0
    if (-not [int]::TryParse("$Value", [ref]$n)) { $n = $Default }
    return [Math]::Max($Min, [Math]::Min($Max, $n))
}

function ConvertTo-IsoText { param($Date)
    if ($null -eq $Date) { return $null }
    return ([datetime]$Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

function ConvertFrom-IsoText { param($Text)
    if ($null -eq $Text -or "$Text" -eq "") { return $null }
    if ($Text -is [datetime]) { return $Text.ToLocalTime() }
    try { return [datetime]::Parse("$Text", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { return $null }
}

# Replaces a file in one step, so a reader sees either the old complete file or the new
# complete file. (Move-Item -Force deletes the destination first, which leaves a short
# gap with no file at all.) Retries briefly in case another process is reading it.
function Write-FileAtomic { param([string]$Path, [string]$Text)
    $tmp = "$Path.$PID.tmp"
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($true)))
    for ($i = 1; $i -le 10; $i++) {
        try {
            if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) }
            else { [System.IO.File]::Move($tmp, $Path) }
            return
        } catch {
            if ($i -eq 10) { try { [System.IO.File]::Delete($tmp) } catch { }; throw }
            Start-Sleep -Milliseconds 60
        }
    }
}

function Get-FileStamp { param([string]$Path)
    try { if ([System.IO.File]::Exists($Path)) { return [System.IO.File]::GetLastWriteTimeUtc($Path) } } catch { }
    return $null
}

function Get-ItemById { param([string]$Id)
    foreach ($i in $script:Items) { if ($i.Id -eq $Id) { return $i } }
    return $null
}

# What the item points at, in the form a person would recognise. Port items used to show
# only the host, which made two ports on one server look identical.
function Get-TargetLabel { param($Item)
    switch ($Item.Type) {
        "Port"      { return "$($Item.HostName):$($Item.Port)" }
        "Url"       { return "$($Item.Url)" }
        "VMService" { return "$($Item.Target) @ $($Item.VMName)" }
        "VMProcess" { return "$($Item.Target) @ $($Item.VMName)" }
        default     { return "$($Item.Target)" }
    }
}

# ==================================================================
#  Saved state (survives restarts)
#  ---------------------------------------------------------------
#  Uptime, open incidents, "already emailed about this" flags and - most importantly -
#  the backup-drive rotation clock used to live in memory only, so every reboot quietly
#  reset the rotation countdown to zero. They now live in state.json. A window opened
#  while the background task is monitoring reads the same file, so it shows live status.
# ==================================================================
$script:StatePath   = Join-Path $script:ConfigDir "state.json"
$script:HistoryPath = Join-Path $script:ConfigDir "history.json"
$script:CommandDir  = Join-Path $script:ConfigDir "commands"
$script:StateDirty = $false; $script:HistoryDirty = $false; $script:IncidentDirty = $false; $script:UiDirty = $true
$script:LastStateSave = [datetime]::MinValue; $script:LastHistorySave = [datetime]::MinValue
$script:StateStamp = $null; $script:HistoryStamp = $null
$script:MaintenanceUntil = $null; $script:MaintenanceBy = ""
$script:LastEmail = $null
$script:History   = @{}                                             # item id -> @{ 'yyyy-MM-dd' = @(checks, available) }
$script:Incidents = New-Object System.Collections.ArrayList         # newest last
$script:StateFields = @('ConsecutiveFailures','ConsecutiveWarnings','RestartAttemptsMade','EmailSentForIncident','LastStatus','LastMessage','CertDaysLeft','TotalChecks','TotalAvailable','LastResponseMs','DriveWasPresent','LastDriveSerial','DownDetail')
$script:StateDates  = @('LastEmailSentTime','LastChecked','DownSince','LastRotationTime','DriveLastSeen','SnoozeUntil')

function Save-RuntimeState { param([switch]$Force)
    if (-not $script:IsPrimaryInstance) { return }
    $now = Get-Date
    $age = ($now - $script:LastStateSave).TotalSeconds
    # Written at most every 15s when something changed, and at least once a minute so a
    # viewer window can tell the monitoring instance is still alive.
    if ($Force -or ($script:StateDirty -and $age -ge 15) -or $age -ge 60) {
        try {
            $items = [ordered]@{}
            foreach ($it in $script:Items) {
                Ensure-ItemState -Item $it
                $st = $script:ItemState[$it.Id]; $o = [ordered]@{}
                foreach ($f in $script:StateFields) { $o[$f] = $st[$f] }
                foreach ($f in $script:StateDates)  { $o[$f] = ConvertTo-IsoText $st[$f] }
                $o['NextCheckTime'] = ConvertTo-IsoText $st.NextCheckTime
                $items[$it.Id] = $o
            }
            $doc = [ordered]@{
                Written = ConvertTo-IsoText $now; ProcessId = $PID; Paused = [bool]$script:IsPaused
                MaintenanceUntil = ConvertTo-IsoText $script:MaintenanceUntil; MaintenanceBy = $script:MaintenanceBy
                LastHeartbeatDate = "$($script:LastHeartbeatDate)"; LastReportedBootTime = "$($script:General.LastReportedBootTime)"
                WebStatus = "$($script:WebStatus)"; Items = $items
            }
            Write-FileAtomic -Path $script:StatePath -Text ($doc | ConvertTo-Json -Depth 5 -Compress)
            $script:StateDirty = $false; $script:LastStateSave = $now
        } catch { $script:LastStateSave = $now; Write-Log "Could not save state: $($_.Exception.Message)" }
    }
    # Daily totals can wait five minutes; the start or end of an outage is saved within 15s.
    $wait = if ($script:IncidentDirty) { 15 } else { 300 }
    if ($script:HistoryDirty -and ($Force -or ($now - $script:LastHistorySave).TotalSeconds -ge $wait)) {
        try {
            $inc = @(); foreach ($x in $script:Incidents) { $inc += [ordered]@{ Id=$x.Id; Name=$x.Name; Type=$x.Type; Detail=$x.Detail; Start=(ConvertTo-IsoText $x.Start); End=(ConvertTo-IsoText $x.End) } }
            Write-FileAtomic -Path $script:HistoryPath -Text ([ordered]@{ Days=$script:History; Incidents=$inc } | ConvertTo-Json -Depth 5 -Compress)
            $script:HistoryDirty = $false; $script:IncidentDirty = $false; $script:LastHistorySave = $now
        } catch { $script:LastHistorySave = $now; Write-Log "Could not save history: $($_.Exception.Message)" }
    }
}

function Import-RuntimeState {
    $script:StateStamp = Get-FileStamp $script:StatePath
    if ($script:StateStamp) {
        try {
            $doc = [System.IO.File]::ReadAllText($script:StatePath) | ConvertFrom-Json
            $script:MaintenanceUntil = ConvertFrom-IsoText (Get-Prop $doc 'MaintenanceUntil' $null)
            $script:MaintenanceBy = "$(Get-Prop $doc 'MaintenanceBy' '')"
            $script:LastHeartbeatDate = "$(Get-Prop $doc 'LastHeartbeatDate' '')"
            $boot = Get-Prop $doc 'LastReportedBootTime' ''
            if ($boot -is [datetime]) { $boot = $boot.ToString("o") }
            if ("$boot") { $script:General.LastReportedBootTime = "$boot" }
            if (-not $script:IsPrimaryInstance) {
                $script:IsPaused = [bool](Get-Prop $doc 'Paused' $false)
                $script:WebStatus = "$(Get-Prop $doc 'WebStatus' '')"
            }
            $saved = Get-Prop $doc 'Items' $null
            foreach ($it in $script:Items) {
                Ensure-ItemState -Item $it
                $o = Get-Prop $saved $it.Id $null
                if (-not $o) { continue }
                $st = $script:ItemState[$it.Id]
                foreach ($f in $script:StateFields) { $v = Get-Prop $o $f $null; if ($null -ne $v) { $st[$f] = $v } }
                foreach ($f in $script:StateDates)  { $st[$f] = ConvertFrom-IsoText (Get-Prop $o $f $null) }
                if (-not $script:IsPrimaryInstance) { $st.NextCheckTime = ConvertFrom-IsoText (Get-Prop $o 'NextCheckTime' $null) }
            }
        } catch { Write-Log "Saved state could not be read, starting fresh: $($_.Exception.Message)" }
    }
    $script:UiDirty = $true
}

function Import-History {
    $script:HistoryStamp = Get-FileStamp $script:HistoryPath
    if (-not $script:HistoryStamp) { return }
    try {
        $doc = [System.IO.File]::ReadAllText($script:HistoryPath) | ConvertFrom-Json
        $script:History = @{}
        $days = Get-Prop $doc 'Days' $null
        if ($days) {
            foreach ($p in $days.PSObject.Properties) {
                $h = @{}
                foreach ($d in $p.Value.PSObject.Properties) { $h[$d.Name] = @([int]$d.Value[0], [int]$d.Value[1]) }
                $script:History[$p.Name] = $h
            }
        }
        $script:Incidents.Clear()
        foreach ($x in @(Get-Prop $doc 'Incidents' @())) {
            [void]$script:Incidents.Add(@{ Id="$($x.Id)"; Name="$($x.Name)"; Type="$($x.Type)"; Detail="$($x.Detail)"; Start=(ConvertFrom-IsoText $x.Start); End=(ConvertFrom-IsoText $x.End) })
        }
    } catch { Write-Log "History could not be read, starting fresh: $($_.Exception.Message)" }
}

function Add-HistorySample { param($Item, [bool]$Available)
    $day = (Get-Date).ToString("yyyy-MM-dd")
    if (-not $script:History.ContainsKey($Item.Id)) { $script:History[$Item.Id] = @{} }
    $h = $script:History[$Item.Id]
    if (-not $h.ContainsKey($day)) {
        $h[$day] = @(0, 0)
        $cut = (Get-Date).AddDays(-90).ToString("yyyy-MM-dd")
        foreach ($k in @($h.Keys)) { if ($k -lt $cut) { $h.Remove($k) } }
    }
    $h[$day][0]++; if ($Available) { $h[$day][1]++ }
    $script:HistoryDirty = $true
}

# Uptime over the last N days from the daily totals; $null when there is no data yet.
function Get-HistoryPercent { param([string]$Id, [int]$Days = 30)
    if (-not $script:History.ContainsKey($Id)) { return $null }
    $cut = (Get-Date).AddDays(1 - $Days).ToString("yyyy-MM-dd"); $c = 0; $a = 0
    foreach ($k in $script:History[$Id].Keys) { if ($k -ge $cut) { $c += $script:History[$Id][$k][0]; $a += $script:History[$Id][$k][1] } }
    if ($c -le 0) { return $null }
    # Round down: 99.996% must not be displayed as a perfect 100.
    return [Math]::Floor(10000.0 * $a / $c) / 100
}

function Open-Incident { param($Item, [string]$Detail)
    foreach ($x in $script:Incidents) { if ($x.Id -eq $Item.Id -and -not $x.End) { return } }
    [void]$script:Incidents.Add(@{ Id=$Item.Id; Name=$Item.Name; Type=$Item.Type; Detail=$Detail; Start=$(if ($script:ItemState[$Item.Id].DownSince) { $script:ItemState[$Item.Id].DownSince } else { Get-Date }); End=$null })
    while ($script:Incidents.Count -gt 500) { $script:Incidents.RemoveAt(0) }
    $script:HistoryDirty = $true; $script:IncidentDirty = $true
}
function Close-Incident { param([string]$Id)
    foreach ($x in $script:Incidents) { if ($x.Id -eq $Id -and -not $x.End) { $x.End = Get-Date; $script:HistoryDirty = $true; $script:IncidentDirty = $true } }
}

# Forget runtime data for items that no longer exist.
function Remove-OrphanState {
    $ids = @{}; foreach ($i in $script:Items) { $ids[$i.Id] = $true }
    foreach ($k in @($script:ItemState.Keys)) { if (-not $ids.ContainsKey($k)) { $script:ItemState.Remove($k); Close-Incident $k } }
    foreach ($k in @($script:History.Keys))   { if (-not $ids.ContainsKey($k)) { $script:History.Remove($k); $script:HistoryDirty = $true } }
}

# Puts an edited item in place of the old one. If it now watches something different, its
# old failure count and uptime no longer mean anything, so they are dropped.
function Set-ItemInPlace { param($Old, $New)
    for ($i = 0; $i -lt $script:Items.Count; $i++) { if ($script:Items[$i].Id -eq $Old.Id) { $script:Items[$i] = $New; break } }
    if ($Old.Type -ne $New.Type -or (Get-TargetLabel $Old) -ne (Get-TargetLabel $New)) {
        $script:ItemState.Remove($Old.Id); $script:History.Remove($Old.Id); Close-Incident $Old.Id; $script:HistoryDirty = $true
    }
    Ensure-ItemState -Item $New
    $script:ItemState[$New.Id].NextCheckTime = Get-Date
    $script:StateDirty = $true; $script:UiDirty = $true
}

# "Up" and "Warning" both count as available (a cert nearing expiry isn't an outage);
# only "Down" counts against uptime.
function Get-UptimePercent { param($St)
    if (-not $St -or $St.TotalChecks -le 0) { return $null }
    return [Math]::Round((100.0 * $St.TotalAvailable / $St.TotalChecks), 1)
}

# ==================================================================
#  Config load / save
# ==================================================================
function Read-ConfigDocument { param([string]$Path)
    $doc = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    if (-not $doc -or -not ($doc.PSObject.Properties.Name -contains 'General')) { throw "not a Watchdog config file" }
    return $doc
}

# Copies a parsed config over the current settings. State for items that still exist is kept.
function Set-ConfigFromDocument { param($Doc, [string[]]$SkipGeneral = @(), [string[]]$SkipEmail = @())
    if ($Doc.General) { foreach ($k in @($script:General.Keys)) { if ($k -notin $SkipGeneral -and $null -ne $Doc.General.$k) { $script:General[$k] = $Doc.General.$k } } }
    if ($Doc.Email)   { foreach ($k in @($script:Email.Keys))   { if ($k -notin $SkipEmail   -and $null -ne $Doc.Email.$k)   { $script:Email[$k]   = $Doc.Email.$k } } }
    $new = New-Object System.Collections.ArrayList; $seen = @{}
    foreach ($src in @($Doc.Items)) {
        if ($null -eq $src) { continue }
        $n = Normalize-Item $src
        if ($seen.ContainsKey($n.Id)) { $n.Id = [guid]::NewGuid().ToString() }   # a hand-edited file can repeat an id
        $seen[$n.Id] = $true
        [void]$new.Add($n); Ensure-ItemState -Item $n
    }
    $script:Items = $new
    Remove-OrphanState
    $script:UiDirty = $true
}

function Save-AppConfig {
    try {
        Backup-CurrentConfig
        $plainItems = @(); foreach ($i in $script:Items) { $plainItems += $i }
        $cfg = [ordered]@{ General = $script:General; Email = $script:Email; Items = $plainItems }
        Write-FileAtomic -Path $script:ConfigPath -Text ($cfg | ConvertTo-Json -Depth 8)
        $script:ConfigStamp = Get-FileStamp $script:ConfigPath    # so we don't "reload" our own save
        $script:UiDirty = $true
        return $true
    } catch { Write-Log "Failed to save config: $($_.Exception.Message)"; return $false }
}

# Snapshot the config that's about to be overwritten, so an accidental bad edit + Save
# is always recoverable. Keeps the most recent 10 backups and prunes older ones.
function Backup-CurrentConfig {
    if (-not (Test-Path $script:ConfigPath)) { return }
    try {
        $backupDir = Join-Path $script:ConfigDir "backups"
        if (-not (Test-Path $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
        $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
        Copy-Item -LiteralPath $script:ConfigPath -Destination (Join-Path $backupDir "config-$stamp.json") -Force

        $old = Get-ChildItem -Path $backupDir -Filter "config-*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 10
        foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    } catch { Write-Log "Config backup skipped: $($_.Exception.Message)" }
}

$script:ConfigStamp = $null
# A damaged config used to load as "no items", and the next Save then overwrote the real
# one. Now the damaged file is kept aside and the newest readable backup is used.
function Load-AppConfig {
    $script:ConfigStamp = Get-FileStamp $script:ConfigPath
    if (-not (Test-Path $script:ConfigPath)) { return }
    try { Set-ConfigFromDocument -Doc (Read-ConfigDocument $script:ConfigPath); return }
    catch { Write-Log "Config file could not be read: $($_.Exception.Message)" }
    try { Copy-Item -LiteralPath $script:ConfigPath -Destination (Join-Path $script:ConfigDir "config-damaged-$(Get-Date -Format 'yyyyMMdd-HHmmss').json") -Force } catch { }
    foreach ($f in @(Get-ChildItem -Path (Join-Path $script:ConfigDir "backups") -Filter "config-*.json" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        try {
            Set-ConfigFromDocument -Doc (Read-ConfigDocument $f.FullName)
            Write-Log "WARNING: using the backup $($f.Name) instead. The damaged file was kept as config-damaged-*.json."
            return
        } catch { }
    }
    Write-Log "FAILED to load any config - starting with no items."
}

# Picks up a config saved by another window, the web page or the background task.
function Reload-AppConfig {
    try {
        Set-ConfigFromDocument -Doc (Read-ConfigDocument $script:ConfigPath) -SkipGeneral @('LastReportedBootTime')
        Write-Log "Config reloaded from disk ($($script:Items.Count) item(s))."
        return $true
    } catch { Write-Log "Config reload failed, keeping the current settings: $($_.Exception.Message)"; return $false }
}

# Copy of the config with every password blanked, for moving to another machine.
# Passwords are encrypted to THIS machine and would be useless elsewhere anyway.
function Get-ExportJson {
    $emailCopy = [ordered]@{}; foreach ($k in $script:Email.Keys) { $emailCopy[$k] = $script:Email[$k] }
    $emailCopy.EncryptedPassword = ""
    $itemsCopy = @()
    foreach ($i in $script:Items) { $c = $i | Select-Object *; $c.EncryptedVMPassword = ""; $c.EncryptedRunAsPassword = ""; $itemsCopy += $c }
    $genCopy = [ordered]@{}; foreach ($k in $script:General.Keys) { $genCopy[$k] = $script:General[$k] }
    $genCopy.InstanceName = ""; $genCopy.LastReportedBootTime = ""; $genCopy.WebCertThumbprint = ""   # all belong to this machine
    return ([ordered]@{ General=$genCopy; Email=$emailCopy; Items=$itemsCopy } | ConvertTo-Json -Depth 8)
}

function Export-ConfigToFile { param([string]$Path)
    try {
        [System.IO.File]::WriteAllText($Path, (Get-ExportJson), (New-Object System.Text.UTF8Encoding($true)))
        Write-Log "Config exported to $Path (passwords stripped)."
        return $true
    } catch { Write-Log "Export failed: $($_.Exception.Message)"; return $false }
}

# Web settings are skipped on import: a file from another machine must not be able to open
# this machine's web page to the network or change who may sign in to it.
$script:ImportSkipGeneral = @('InstanceName','LastReportedBootTime','WebEnabled','WebAllowRemote','WebPort','WebAdminGroup','WebViewerGroup','WebCertThumbprint')
function Import-ConfigDocument { param($Doc)
    $vm = @{}; $ra = @{}
    foreach ($i in $script:Items) { $vm[$i.Id] = $i.EncryptedVMPassword; $ra[$i.Id] = $i.EncryptedRunAsPassword }
    Set-ConfigFromDocument -Doc $Doc -SkipGeneral $script:ImportSkipGeneral -SkipEmail @('EncryptedPassword')
    foreach ($i in $script:Items) {     # re-importing on the same machine keeps the passwords it already has
        if (-not $i.EncryptedVMPassword -and $vm[$i.Id])    { $i.EncryptedVMPassword = $vm[$i.Id] }
        if (-not $i.EncryptedRunAsPassword -and $ra[$i.Id]) { $i.EncryptedRunAsPassword = $ra[$i.Id] }
    }
}
function Import-ConfigFromFile { param([string]$Path)
    try {
        Import-ConfigDocument -Doc (Read-ConfigDocument $Path)
        Write-Log "Config imported from $Path ($($script:Items.Count) item(s)). Re-enter any passwords, then Save."
        return $true
    } catch { Write-Log "Import failed: $($_.Exception.Message)"; return $false }
}

# ==================================================================
#  Logging
# ==================================================================
$script:LastLogRotationCheck = $null
function Invoke-LogRotationIfNeeded {
    # Only actually stat the file every few minutes - Write-Log fires constantly and
    # we don't want a disk hit on every single log line.
    $now = Get-Date
    if ($script:LastLogRotationCheck -and ($now - $script:LastLogRotationCheck).TotalMinutes -lt 5) { return }
    $script:LastLogRotationCheck = $now
    try {
        if (-not (Test-Path $script:LogPath)) { return }
        $sizeMb = (Get-Item $script:LogPath).Length / 1MB
        if ($sizeMb -lt 5) { return }
        $archive = Join-Path $script:ConfigDir ("watchdog-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
        Rename-Item -LiteralPath $script:LogPath -NewName (Split-Path $archive -Leaf) -Force
        # Keep only the 3 most recent archives so old logs don't accumulate forever.
        $old = Get-ChildItem -Path $script:ConfigDir -Filter "watchdog-*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 3
        foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    } catch { }
}

# Classifies a log line so the Log tab can colour it. Purely presentational - the file
# on disk is unchanged plain text.
function Get-LogLineSeverity { param([string]$Message)
    if ($Message -match 'RECOVERED') { return 'Good' }
    if ($Message -cmatch '\bDOWN\b|FAILED|EXPIRED|CRITICAL|OVERDUE|[Ee]rror') { return 'Bad' }
    if ($Message -match 'RECOVERED|back online|sent|Rotated|installed') { return 'Good' }
    if ($Message -match 'WARNING|expiring|grace period|holding off|retry') { return 'Warn' }
    return 'Info'
}

# Repaints the whole Log tab from the file on disk, honouring the filter box. Used when
# the filter changes - simpler and safer than trying to selectively hide RichTextBox lines.
function Reload-LogView {
    $box = $script:UI.LogBox
    if (-not $box -or $box.IsDisposed) { return }
    $filter = ""
    if ($script:UI.TxtLogFilter) { $filter = $script:UI.TxtLogFilter.Text.Trim() }
    $lines = @()
    try { $lines = @(Get-Content -LiteralPath $script:LogPath -Tail 500 -Encoding UTF8 -ErrorAction SilentlyContinue) } catch { }
    $box.Clear()
    foreach ($l in $lines) {
        if ($filter -and ($l -notlike "*$filter*")) { continue }
        $sev = Get-LogLineSeverity -Message $l
        $colour = switch ($sev) {
            'Bad'  { $script:Theme.Red }
            'Good' { [System.Drawing.Color]::FromArgb(15,110,86) }
            'Warn' { [System.Drawing.Color]::FromArgb(133,79,11) }
            default { $script:Theme.Text }
        }
        $box.SelectionStart = $box.TextLength
        $box.SelectionLength = 0
        $box.SelectionColor = $colour
        $box.AppendText("$l`r`n")
    }
    $box.SelectionColor = $box.ForeColor
    $box.SelectionStart = $box.TextLength
    $box.ScrollToCaret()
}

function Write-Log { param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), ($Message -replace '\s*[\r\n]+\s*', ' ')     # one entry, one line
    if ($script:UI.LogBox -and -not $script:UI.LogBox.IsDisposed) {
        $sev = Get-LogLineSeverity -Message $Message
        try {
            $script:UI.LogBox.Invoke([Action]{
                $box = $script:UI.LogBox
                $colour = switch ($sev) {
                    'Bad'  { $script:Theme.Red }
                    'Good' { [System.Drawing.Color]::FromArgb(15,110,86) }
                    'Warn' { [System.Drawing.Color]::FromArgb(133,79,11) }
                    default { $script:Theme.Text }
                }
                # Only append when the filter box is empty or the line matches it, so the
                # view stays consistent with what the filter is showing.
                $filter = ""
                if ($script:UI.TxtLogFilter) { $filter = $script:UI.TxtLogFilter.Text.Trim() }
                if ($filter -and ($line -notlike "*$filter*")) { return }
                if ($box.TextLength -gt 400000) { $box.Clear(); $box.AppendText("(older entries are in the log file)`r`n") }   # keep a window left open for months light
                $box.SelectionStart = $box.TextLength
                $box.SelectionLength = 0
                $box.SelectionColor = $colour
                $box.AppendText("$line`r`n")
                $box.SelectionColor = $box.ForeColor
                if (-not $script:UI.ChkLogFollow -or $script:UI.ChkLogFollow.Checked) {
                    $box.SelectionStart = $box.TextLength
                    $box.ScrollToCaret()
                }
            }) 
        } catch { }
    }
    # The background task and a window can both be writing, so share the file and retry.
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("$line`r`n")
    foreach ($try in 1..5) {
        try {
            $fs = New-Object System.IO.FileStream($script:LogPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            break
        } catch { Start-Sleep -Milliseconds 20 }
    }
    Invoke-LogRotationIfNeeded
}

# ==================================================================
#  DPAPI password helpers
# ==================================================================
# Passwords are encrypted with DPAPI at LocalMachine scope so that whichever account
# the app runs under (your login, a service account, or SYSTEM at boot) can decrypt
# them on this machine. Blobs are prefixed "M:" (machine) so we can still read older
# user-scope blobs written by earlier versions.
function Protect-PlainPassword { param([string]$Plain)
    if ([string]::IsNullOrEmpty($Plain)) { return "" }
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
        $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return "M:" + [Convert]::ToBase64String($enc)
    } catch {
        # Fallback: user-scope SecureString (still works, but only for this user)
        try { return "U:" + (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString $Plain -AsPlainText -Force)) } catch { return "" }
    }
}
function Unprotect-ToPlainPassword { param([string]$Enc)
    if ([string]::IsNullOrEmpty($Enc)) { return "" }
    try {
        if ($Enc.StartsWith("M:")) {
            $bytes = [Convert]::FromBase64String($Enc.Substring(2))
            $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
            return [System.Text.Encoding]::UTF8.GetString($dec)
        }
        $blob = if ($Enc.StartsWith("U:")) { $Enc.Substring(2) } else { $Enc }
        $sec  = ConvertTo-SecureString $blob
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $p    = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        return $p
    } catch { return "" }
}

# ==================================================================
#  Email  (uses Send-MailMessage - the same method the user verified works
#          against Office 365 / Outlook)
# ==================================================================
function Get-InstanceName {
    if (-not [string]::IsNullOrWhiteSpace($script:General.InstanceName)) { return $script:General.InstanceName.Trim() }
    return $env:COMPUTERNAME
}

# Cache the actual Windows boot time once per process - it doesn't change, and querying
# WMI on every single check would be wasteful.
$script:SystemBootTime = $null
function Get-SystemBootTime {
    if (-not $script:SystemBootTime) {
        try { $script:SystemBootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime }
        catch { $script:SystemBootTime = Get-Date }   # fail safe: if we can't tell, assume "just booted" so nothing suppresses forever
    }
    return $script:SystemBootTime
}

# True for the configured number of minutes after the machine actually rebooted - NOT
# after Watchdog itself started, so restarting Watchdog mid-day (a config change, a
# crash) doesn't suppress alerting; only a genuine Windows boot does. Checks still run
# and the dashboard still updates during this window - only outbound alert emails and
# auto-restart actions are held back, so nothing looks like it's "down" just because
# it (or a VM it depends on) hasn't finished starting yet.
function Test-InStartupGracePeriod {
    if ([int]$script:General.StartupGraceMinutes -le 0) { return $false }
    return (Get-Date) -lt (Get-SystemBootTime).AddMinutes([int]$script:General.StartupGraceMinutes)
}

# ------------------------------------------------------------------
#  Server restart / outage detection
#  ---------------------------------------------------------------
#  Distinguishes an UNEXPECTED outage (power loss, hard lockup - Windows logs event
#  6008, "the previous system shutdown was unexpected") from a PLANNED restart (event
#  1074 records who requested it and often why). That distinction is the whole point:
#  a "server booted" email after every routine Windows Update reboot would just be
#  noise, so the default mode only reports the unexpected kind.
#  Reported at most ONCE per boot - the boot timestamp is persisted to config as soon
#  as the notice is queued, so restarting Watchdog itself can't re-trigger it.
# ------------------------------------------------------------------
function Get-LastBootClassification {
    $bootTime = Get-SystemBootTime
    $result = @{ Kind = 'Unknown'; Detail = 'Cause could not be determined'; PreviousShutdown = $null; Requestor = '' }
    try {
        # Windows writes 6008 just AFTER an unclean boot, so only look from this boot on:
        # one left over from this morning's crash must not make tonight's planned restart
        # look unexpected. 1074 is written before the shutdown, so that one looks back.
        $since = $bootTime.AddHours(-24)

        $unexpected = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Id=6008; StartTime=$bootTime.AddMinutes(-5) } -MaxEvents 5 -ErrorAction SilentlyContinue)
        if ($unexpected.Count -gt 0) {
            $evt = $unexpected | Sort-Object TimeCreated -Descending | Select-Object -First 1
            $result.Kind = 'Unexpected'
            $result.Detail = 'Windows reported the previous shutdown as unexpected (power loss, hard lockup, or forced power-off).'
            # 6008's message embeds the time the system actually stopped; the event's own
            # timestamp is when Windows noticed on the way back up, which is close enough
            # to boot time to be useless for measuring downtime - so prefer the recorded
            # shutdown time when we can get it, and fall back to nothing rather than lying.
            try {
                if ($evt.Properties -and $evt.Properties.Count -ge 2) {
                    $parsed = [datetime]::MinValue
                    $candidate = "$($evt.Properties[1].Value) $($evt.Properties[0].Value)" -replace '[\u200e\u200f]', ''   # Windows hides direction marks in the date
                    if ([datetime]::TryParse($candidate, [ref]$parsed)) { $result.PreviousShutdown = $parsed }
                }
            } catch { }
            return $result
        }

        $planned = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Id=1074; StartTime=$since; EndTime=$bootTime.AddMinutes(1) } -MaxEvents 5 -ErrorAction SilentlyContinue)
        if ($planned.Count -gt 0) {
            $evt = $planned | Sort-Object TimeCreated -Descending | Select-Object -First 1
            $result.Kind = 'Planned'
            $result.Detail = 'A normal, requested shutdown/restart.'
            try {
                if ($evt.Properties -and $evt.Properties.Count -ge 1) { $result.Requestor = "$($evt.Properties[0].Value)" }
            } catch { }
            $result.PreviousShutdown = $evt.TimeCreated
            return $result
        }
    } catch {
        # Event log unreadable (permissions, a locked-down box, a Windows build that
        # behaves differently) - degrade to "we know it restarted, not why" rather than
        # erroring out or going silent.
        $result.Detail = "Cause could not be determined (event log unavailable: $($_.Exception.Message))"
    }
    return $result
}

# On a Hyper-V host, an outage took the guests down too - listing the VM State items
# that came back turns "the host restarted" into "here's what came back with it".
function Get-VMStateSummaryForOutage {
    $vmItems = @($script:Items | Where-Object { $_.Type -eq 'VMState' -and $_.Enabled })
    if ($vmItems.Count -eq 0) { return "" }
    $rows = ""
    foreach ($it in $vmItems) {
        Ensure-ItemState -Item $it
        $st = $script:ItemState[$it.Id]
        $status = if ($st.LastStatus) { $st.LastStatus } else { "Unknown" }
        $dot = switch ($status) { "Up"{"#2ECC71"} "Down"{"#E24B4A"} default{"#8C929B"} }
        $bg  = switch ($status) { "Up"{"#eafaf1"} "Down"{"#fdecea"} default{"#f4f4f5"} }
        $rows += "<tr style='background:$bg;'><td style='padding:6px 14px;font-size:13px;color:#222222;'><span style='display:inline-block;width:7px;height:7px;border-radius:50%;background:$dot;margin-right:6px;'></span>$(ConvertTo-HtmlText $it.Name)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$status</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$(ConvertTo-HtmlText $st.LastMessage)</td></tr>"
    }
    "<div style='padding:12px 20px 4px 20px;font-size:12px;color:#888888;'>VMs on this host:</div>" +
    "<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;'>$rows</table>"
}

$script:RestartNoticeChecked = $false
function Check-RestartNotice {
    if ($script:RestartNoticeChecked) { return }
    $mode = "$($script:General.RestartNotifyMode)"
    if ($mode -ne 'UnexpectedOnly' -and $mode -ne 'All') { $script:RestartNoticeChecked = $true; return }

    # Wait out the startup grace period first - this notice shouldn't compete with the
    # boot storm it's reporting on, and the VM summary is more accurate once things settle.
    if (Test-InStartupGracePeriod) { return }

    $bootTime = Get-SystemBootTime
    $bootKey = $bootTime.ToString("o")
    # Windows recalculates the boot time whenever the clock is corrected, so it can move by a
    # few seconds. An exact comparison reported the same boot twice.
    $lastBoot = [datetime]::MinValue
    $known = [datetime]::TryParse("$($script:General.LastReportedBootTime)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$lastBoot)
    if ($known -and [Math]::Abs(($lastBoot - $bootTime).TotalMinutes) -lt 10) { $script:RestartNoticeChecked = $true; return }

    $class = Get-LastBootClassification
    if ($mode -eq 'UnexpectedOnly' -and $class.Kind -ne 'Unexpected') {
        # Still record it so we don't re-evaluate this boot forever.
        $script:General.LastReportedBootTime = $bootKey; Save-RuntimeState -Force
        $script:RestartNoticeChecked = $true
        Write-Log "Restart detected ($($class.Kind)) - not reported (mode is Unexpected-only)."
        return
    }

    $isUnexpected = ($class.Kind -eq 'Unexpected')
    $statusWord = if ($isUnexpected) { "OUTAGE" } else { "RESTARTED" }
    $subjectName = if ($isUnexpected) { "$(Get-InstanceName) restarted unexpectedly" } else { "$(Get-InstanceName) came back up" }

    $details = [ordered]@{
        "Machine"   = "$(Get-InstanceName) ($env:COMPUTERNAME)"
        "Booted at" = $bootTime.ToString("yyyy-MM-dd HH:mm:ss")
        "Cause"     = $class.Detail
    }
    if ($class.Requestor) { $details["Requested by"] = $class.Requestor }
    # Only report downtime if it looks sane - a clock change (or a misparsed event) can
    # otherwise produce a negative or absurd duration, which is worse than saying nothing.
    if ($class.PreviousShutdown) {
        $span = $bootTime - $class.PreviousShutdown
        if ($span.TotalSeconds -gt 0 -and $span.TotalDays -lt 30) {
            $details["Went down at"] = $class.PreviousShutdown.ToString("yyyy-MM-dd HH:mm:ss")
            $details["Down for"]     = Format-FriendlyDuration $span
        }
    }

    # Deliberately NOT routed through the alert batch - this is a one-off machine-level
    # event, and burying "the server lost power" inside a digest of item alerts would
    # badly undersell it.
    $vmSummary = Get-VMStateSummaryForOutage
    $note = if ($isUnexpected) { "Worth checking that everything came back cleanly." } else { "" }
    Send-AlertEmail -Status $statusWord -ItemName $subjectName -Details $details -Note $note -Kind 'Restart' -ExtraHtml $vmSummary

    # Persist immediately (not at the next general save) so a crash right after sending
    # can't cause a duplicate notice on the next start.
    $script:General.LastReportedBootTime = $bootKey; Save-RuntimeState -Force
    $script:RestartNoticeChecked = $true
    Write-Log "Restart notice queued ($($class.Kind))."
}

# Friendly label for a monitor type, used in email bodies (and the dashboard).
function Get-TypeLabel { param([string]$Type)
    switch ($Type) {
        "Service"     { "Service" }
        "Process"     { "Process" }
        "Port"        { "TCP Port" }
        "Ping"        { "Ping" }
        "Disk"        { "Disk Space" }
        "Url"         { "HTTP(S) URL" }
        "Cert"        { "TLS Certificate" }
        "VMService"   { "VM Service" }
        "VMProcess"   { "VM Process" }
        "VMState"     { "VM State" }
        "BackupDrive" { "Backup Drive" }
        default       { $Type }
    }
}

# If the person already put "Name <addr>" in the From field, pull out just addr -
# we're about to wrap it in our own "Watchdog (machine) <addr>" display name.
function Get-BareEmailAddress { param([string]$AddressField)
    if ($AddressField -match '<([^>]+)>') { return $Matches[1].Trim() }
    return $AddressField.Trim()
}

# ------------------------------------------------------------------
#  HTML email templating - each incident type gets its own color and
#  a clean details table instead of a wall of pre-formatted text.
# ------------------------------------------------------------------
function Get-StatusEmailColor { param([string]$Status)
    switch -Regex ($Status) {
        '^(DOWN|EXPIRED|CRITICAL|ALERT|OUTAGE)$' { '#E24B4A' }
        '^(UP|RENEWED|ROTATED)$'                 { '#2ECC71' }
        '^(EXPIRING|OVERDUE|NOTICE|LOW SPACE|SLOW)$'            { '#E6A014' }
        '^(DAILY|RESTARTED)$'                    { '#3B82C4' }
        default                                  { '#8C929B' }   # TEST and anything else
    }
}

# Turns a TimeSpan into a short human string, e.g. "12 minutes", "2 hours 5 minutes".
function Format-FriendlyDuration { param([TimeSpan]$Span)
    if ($Span.TotalMinutes -lt 1) { return "under a minute" }
    if ($Span.TotalHours -lt 1) { return "{0:N0} minute{1}" -f $Span.Minutes, $(if ($Span.Minutes -ne 1) { "s" } else { "" }) }
    if ($Span.TotalDays -lt 1) {
        $h = [int]$Span.Hours; $m = [int]$Span.Minutes
        return "$h hour$(if ($h -ne 1) {'s'}) $m minute$(if ($m -ne 1) {'s'})"
    }
    $d = [int]$Span.Days; $h = [int]$Span.Hours
    return "$d day$(if ($d -ne 1) {'s'}) $h hour$(if ($h -ne 1) {'s'})"
}

# HTML email clients (Outlook especially) need table-based layout with inline styles -
# no CSS variables, no flexbox/grid, no external stylesheets. $Details is an ordered
# dictionary of Label -> Value rows. $BodyHtmlOverride, if given, replaces the details
# table entirely (used for the heartbeat's per-item table).
function Build-AlertHtml {
    param(
        [string]$Status,
        [string]$ItemName,
        $Details = [ordered]@{},
        [string]$Note = "",
        [string]$BodyHtmlOverride = "",
        [string]$ExtraHtml = ""
    )
    $color = Get-StatusEmailColor -Status $Status
    $inst = Get-InstanceName

    if ($BodyHtmlOverride) {
        $middle = $BodyHtmlOverride
    } else {
        $rows = ""
        foreach ($k in $Details.Keys) {
            $rows += "<tr><td style='padding:8px 20px;color:#888888;font-size:12px;width:38%;border-bottom:1px solid #eeeeee;vertical-align:top;'>$(ConvertTo-HtmlText $k)</td><td style='padding:8px 20px;color:#222222;font-size:13px;border-bottom:1px solid #eeeeee;'>$(ConvertTo-HtmlText $Details[$k])</td></tr>"
        }
        $middle = "<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;'>$rows</table>"
    }
    $noteHtml = if ($Note) { "<div style='padding:10px 20px;color:#444444;font-size:13px;background:#f7f7f8;'>$(ConvertTo-HtmlText $Note)</div>" } else { "" }

    @"
<html><body style="margin:0;padding:0;background:#f2f3f5;font-family:Segoe UI,Arial,sans-serif;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f2f3f5;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="480" cellpadding="0" cellspacing="0" style="background:#ffffff;">
<tr><td style="background:$color;padding:16px 20px;">
<span style="color:#ffffff;font-size:19px;font-weight:bold;">$Status</span>
<div style="color:#ffffff;font-size:14px;opacity:0.9;">$(ConvertTo-HtmlText $ItemName)</div>
</td></tr>
<tr><td>$middle</td></tr>
<tr><td>$ExtraHtml</td></tr>
<tr><td>$noteHtml</td></tr>
<tr><td style="padding:10px 20px;background:#f7f7f8;color:#999999;font-size:11px;">Watchdog ($(ConvertTo-HtmlText $inst))</td></tr>
</table>
</td></tr>
</table>
</body></html>
"@
}

# Color-coded per-item table for the daily heartbeat, instead of the old monospace
# text block (which often misaligns in HTML-only mail clients).
function Build-HeartbeatTableHtml {
    $rowsHtml = ""
    foreach ($it in $script:Items) {
        Ensure-ItemState -Item $it
        $st = $script:ItemState[$it.Id]
        $status = if (-not $it.Enabled) { "Disabled" } else { $st.LastStatus }
        $bg  = switch ($status) { "Up"{"#eafaf1"} "Down"{"#fdecea"} "Warning"{"#fff8e6"} default{"#f4f4f5"} }
        $dot = switch ($status) { "Up"{"#2ECC71"} "Down"{"#E24B4A"} "Warning"{"#E6A014"} default{"#8C929B"} }
        $uptime = Get-HistoryPercent -Id $it.Id -Days 30
        $uptimeStr = if ($null -ne $uptime) { "$uptime%" } else { "-" }
        $respStr = if ($null -ne $st.LastResponseMs) { "$($st.LastResponseMs) ms" } else { "-" }
        $rowsHtml += "<tr style='background:$bg;'><td style='padding:6px 14px;font-size:13px;color:#222222;'><span style='display:inline-block;width:7px;height:7px;border-radius:50%;background:$dot;margin-right:6px;'></span>$(ConvertTo-HtmlText $it.Name)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$status</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$uptimeStr</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$respStr</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$(ConvertTo-HtmlText $st.LastMessage)</td></tr>"
    }
    if ([string]::IsNullOrEmpty($rowsHtml)) {
        return "<div style='padding:14px 20px;color:#888888;font-size:13px;'>No items are configured.</div>"
    }
    "<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;font-size:12px;'>" +
    "<tr style='background:#f7f7f8;'><td style='padding:6px 14px;color:#888888;'>NAME</td><td style='padding:6px 14px;color:#888888;'>STATUS</td><td style='padding:6px 14px;color:#888888;'>30 DAYS</td><td style='padding:6px 14px;color:#888888;'>RESP</td><td style='padding:6px 14px;color:#888888;'>DETAIL</td></tr>" +
    "$rowsHtml</table>"
}

# ------------------------------------------------------------------
#  Alert batching (digest mode) - OFF by default (window = 0).
#  ---------------------------------------------------------------
#  If several things go Down/Warning within a short window of each other (e.g. the
#  whole host loses network and takes out several checks at once), sending one grouped
#  email reads a lot better than a flood of separate ones. This only ever affects
#  DOWN/WARNING alert emails - recovery, heartbeat, and test emails always send right
#  away, and auto-restart actions are never delayed by this, only the notification.
#  The batch queue lives in memory only: if Watchdog restarts while something is
#  sitting in an unflushed batch, that particular pending alert doesn't survive the
#  restart - consistent with how all the other in-memory incident tracking already
#  resets on restart, but worth knowing if you set a long window.
# ------------------------------------------------------------------
# An ArrayList, not a generic List: PowerShell fails with "Argument types do not match" when
# it copies a generic list with @(...), and that silently stopped grouped alerts sending.
$script:AlertBatch = New-Object System.Collections.ArrayList
$script:AlertBatchWindowStart = $null

# Called instead of sending immediately when batching is on. Dedupes by ItemId so an
# item whose own retry throttle fires again before the batch flushes doesn't end up
# queued twice.
function Add-ToAlertBatch {
    param([string]$ItemId, [string]$ItemName, [string]$TypeLabel, [string]$Target, [string]$StatusWord, [string]$Detail, [string]$Kind)
    $existing = $script:AlertBatch | Where-Object { $_.ItemId -eq $ItemId } | Select-Object -First 1
    if ($existing) {
        $existing.StatusWord = $StatusWord; $existing.Detail = $Detail; $existing.Kind = $Kind
        return
    }
    if ($script:AlertBatch.Count -eq 0) { $script:AlertBatchWindowStart = Get-Date }
    $script:AlertBatch.Add([PSCustomObject]@{
        ItemId=$ItemId; ItemName=$ItemName; TypeLabel=$TypeLabel; Target=$Target; StatusWord=$StatusWord; Detail=$Detail; Kind=$Kind
    }) | Out-Null
}

function Build-BatchTableHtml {
    param($Records)
    $rowsHtml = ""
    foreach ($rec in $Records) {
        $bg  = if ($rec.Kind -eq 'Down') { "#fdecea" } else { "#fff8e6" }
        $dot = Get-StatusEmailColor -Status $rec.StatusWord
        $rowsHtml += "<tr style='background:$bg;'><td style='padding:6px 14px;font-size:13px;color:#222222;'><span style='display:inline-block;width:7px;height:7px;border-radius:50%;background:$dot;margin-right:6px;'></span>$(ConvertTo-HtmlText $rec.ItemName)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$($rec.TypeLabel)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$(ConvertTo-HtmlText $rec.Target)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$($rec.StatusWord)</td><td style='padding:6px 14px;font-size:12px;color:#555555;'>$(ConvertTo-HtmlText $rec.Detail)</td></tr>"
    }
    "<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;font-size:12px;'>" +
    "<tr style='background:#f7f7f8;'><td style='padding:6px 14px;color:#888888;'>NAME</td><td style='padding:6px 14px;color:#888888;'>TYPE</td><td style='padding:6px 14px;color:#888888;'>TARGET</td><td style='padding:6px 14px;color:#888888;'>STATUS</td><td style='padding:6px 14px;color:#888888;'>DETAIL</td></tr>" +
    "$rowsHtml</table>"
}

# Called every scheduler tick. If the batch is non-empty and has been open at least as
# long as the configured window, sends it - as a normal single-item email if only one
# thing ended up in it, or as a grouped digest if there's more than one.
function Flush-AlertBatchIfDue {
    if ($script:AlertBatch.Count -eq 0) { return }
    $windowSec = [int]$script:General.AlertBatchWindowSec
    # If batching was switched off while items were still queued, don't strand them -
    # flush what's already collected right now rather than waiting on a window that no
    # longer exists. (Returning early here would leave the queue orphaned indefinitely.)
    if ($windowSec -gt 0) {
        if (-not $script:AlertBatchWindowStart) { $script:AlertBatchWindowStart = Get-Date }
        if (((Get-Date) - $script:AlertBatchWindowStart).TotalSeconds -lt $windowSec) { return }
    }

    $records = @($script:AlertBatch)
    $script:AlertBatch.Clear()
    $script:AlertBatchWindowStart = $null

    if ($records.Count -eq 1) {
        $r = $records[0]
        $details = [ordered]@{ "Type" = $r.TypeLabel; "Target" = $r.Target; "Detail" = $r.Detail }
        Send-AlertEmail -Status $r.StatusWord -ItemName $r.ItemName -Details $details -ItemId $r.ItemId -Kind $r.Kind
        return
    }

    $hasDown = @($records | Where-Object { $_.Kind -eq 'Down' }).Count -gt 0
    $batchStatus = if ($hasDown) { "ALERT" } else { "NOTICE" }
    Send-AlertEmail -Status $batchStatus -ItemName "$($records.Count) items need attention" -BodyHtmlOverride (Build-BatchTableHtml -Records $records) -Kind 'Batch' -BatchItems $records
}

# ------------------------------------------------------------------
#  Non-blocking email sending
#  ---------------------------------------------------------------
#  Send-MailMessage takes at least a second or two even on success (TLS handshake,
#  auth, transmit), and WinForms is single-threaded - if that call happened directly
#  on the UI thread, the whole window would freeze for the duration (worse if a retry
#  kicks in). So the actual network send runs in a background runspace; the UI thread
#  only ever does a cheap, instant check of whether it's finished yet (via
#  Complete-PendingSends, called every scheduler tick) - it never waits.
# ------------------------------------------------------------------
$script:PendingSends = New-Object System.Collections.Generic.List[object]

function Start-AsyncMailSend {
    param([hashtable]$MailParams, [string]$SubjectLine, [string]$ItemId = "", [string]$Kind = "", $BatchItems = $null, [int]$Tries = 1)
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($p)
        $maxAttempts = 3
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                Send-MailMessage @p
                return @{ Ok = $true; Attempt = $attempt }
            } catch {
                $errMsg = $_.Exception.Message
                if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds 5 }
                else { return @{ Ok = $false; Error = $errMsg } }
            }
        }
    }).AddArgument($MailParams)
    $handle = $ps.BeginInvoke()
    $script:PendingSends.Add(@{
        PS = $ps; Handle = $handle; SubjectLine = $SubjectLine
        ItemId = $ItemId; Kind = $Kind; BatchItems = $BatchItems; Started = Get-Date; MailParams = $MailParams; Tries = $Tries
    }) | Out-Null
}

# Is an email about this item still on its way out (alone or inside a group)?
function Test-SendPending { param([string]$ItemId)
    foreach ($e in $script:PendingSends) {
        if ($e.Kind -notin @('Down','Warning','Batch')) { continue }
        if ($e.ItemId -eq $ItemId) { return $true }
        foreach ($b in @($e.BatchItems)) { if ($b -and $b.ItemId -eq $ItemId) { return $true } }
    }
    return $false
}

# "It's back up" and "the server restarted" are only ever sent once, so if the mail server
# (or the internet link) was down at that moment they used to be lost. Try those again
# every 5 minutes for up to 2 hours. Down/Warning alerts already retry by themselves.
$script:RetrySends = New-Object System.Collections.ArrayList
function Send-DueRetries {
    if ($script:RetrySends.Count -eq 0) { return }
    foreach ($r in @($script:RetrySends)) {
        if ((Get-Date) -lt $r.At) { continue }
        $script:RetrySends.Remove($r)
        Start-AsyncMailSend -MailParams $r.MailParams -SubjectLine $r.SubjectLine -ItemId $r.ItemId -Kind $r.Kind -Tries ($r.Tries + 1)
    }
}

# Marks an item as "people know about this" - but only if the incident the email was about
# is still the current one. If it recovered while the email was being sent, marking it
# would have silenced the NEXT outage.
function Set-AlertDelivered { param([string]$ItemId, $Started)
    if (-not $script:ItemState.ContainsKey($ItemId)) { return }
    $st = $script:ItemState[$ItemId]
    if ($st.LastStatus -notin @('Down','Warning') -or -not $st.DownSince -or $Started -lt $st.DownSince) { return }
    $st.EmailSentForIncident = $true; $st.LastEmailSentTime = Get-Date; $script:StateDirty = $true
}

# Drains any background sends that have finished since the last check - cheap (just
# an IsCompleted flag check) unless something actually completed. Called every
# scheduler tick, from Check Now, and from the headless loop.
function Complete-PendingSends {
    if ($script:PendingSends.Count -eq 0) { return }
    $stillPending = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $script:PendingSends) {
        if (-not $entry.Handle.IsCompleted) { $stillPending.Add($entry) | Out-Null; continue }

        $result = $null
        try { $result = $entry.PS.EndInvoke($entry.Handle) } catch { $result = @{ Ok = $false; Error = $_.Exception.Message } }
        try { $entry.PS.Dispose() } catch { }
        $ok = [bool]($result -and $result.Ok)

        if ($ok) { Write-Log "Email sent: $($entry.SubjectLine)" }
        else {
            Write-Log "Email FAILED ($($entry.SubjectLine)): $($result.Error)"
            if ($entry.Kind -in @('Up','Restart') -and $entry.Tries -lt 24) {
                [void]$script:RetrySends.Add(@{ At=(Get-Date).AddMinutes(5); MailParams=$entry.MailParams; SubjectLine=$entry.SubjectLine; ItemId=$entry.ItemId; Kind=$entry.Kind; Tries=$entry.Tries })
            }
        }
        $script:LastEmail = @{ At=(Get-Date); Ok=$ok; Error="$($result.Error)"; Subject=$entry.SubjectLine }
        $script:UiDirty = $true

        if ($ok -and $entry.ItemId -and $entry.Kind -in @('Down','Warning')) { Set-AlertDelivered -ItemId $entry.ItemId -Started $entry.Started }
        # A group covers several items at once - mark each as if it had been emailed alone.
        if ($ok -and $entry.BatchItems) { foreach ($rec in $entry.BatchItems) { Set-AlertDelivered -ItemId $rec.ItemId -Started $entry.Started } }
        if ($entry.Kind -eq 'Heartbeat' -and $ok) { $script:LastHeartbeatDate = (Get-Date).ToString('yyyy-MM-dd'); $script:StateDirty = $true }
        if ($entry.Kind -eq 'Test') { $script:LastTestEmail = @{ Ok=$ok; Error="$($result.Error)" } }
        if ($entry.Kind -eq 'Test' -and $script:UI.LblTest) {
            if ($ok) { $script:UI.LblTest.ForeColor = $script:Theme.Green; $script:UI.LblTest.Text = "Sent." }
            else { $script:UI.LblTest.ForeColor = $script:Theme.Red; $script:UI.LblTest.Text = "Failed - see Log tab." }
            if ($script:UI.BtnTest) { $script:UI.BtnTest.Enabled = $true }
        }
    }
    $script:PendingSends = $stillPending
}

# Subject is deliberately "STATUS: Name" - on a phone lock screen or a narrow inbox
# list, that's the only part guaranteed to be visible, so the two things that matter
# (what happened, to what) come first. No app-name/machine clutter in the subject -
# those live in the sender display name instead. Body is HTML, styled per status
# (see Build-AlertHtml) - pass -Details for a structured facts table, or
# -BodyHtmlOverride to replace it entirely (used by the heartbeat). Building the
# message is fast (pure string work, no I/O) so it stays synchronous; only the
# actual transmission is handed off to Start-AsyncMailSend. -ItemId/-Kind let
# Complete-PendingSends update the right item's state once the send finishes.
function Send-AlertEmail {
    param(
        [string]$Status,
        [string]$ItemName,
        $Details = [ordered]@{},
        [string]$Note = "",
        [string]$BodyHtmlOverride = "",
        [string]$ItemId = "",
        [string]$Kind = "",
        $BatchItems = $null,
        [string]$ExtraHtml = ""
    )
    if ([string]::IsNullOrWhiteSpace($script:Email.SmtpServer) -or [string]::IsNullOrWhiteSpace($script:Email.To)) {
        # Said once an hour, not at every attempt; the dashboard shows a reminder too.
        if (-not $script:LastSkipLog -or ((Get-Date) - $script:LastSkipLog).TotalMinutes -ge 60) { $script:LastSkipLog = Get-Date; Write-Log "WARNING: email is not set up, so nobody was told: ${Status}: $ItemName" }
        return
    }

    $subjectLine = "${Status}: $ItemName" -replace '[\r\n]+', ' '     # a line break in a subject is refused by mail servers
    # Optional short extra tag some people like (e.g. a site code); off by default.
    if (-not [string]::IsNullOrWhiteSpace($script:Email.SubjectPrefix)) {
        $subjectLine = "$($script:Email.SubjectPrefix.Trim()) $subjectLine"
    }
    $htmlBody = Build-AlertHtml -Status $Status -ItemName $ItemName -Details $Details -Note $Note -BodyHtmlOverride $BodyHtmlOverride -ExtraHtml $ExtraHtml

    # Nearly every mail account sends as itself, so a blank "From" means "the username".
    $sender = Get-BareEmailAddress "$($script:Email.From)"
    if (-not $sender) { $sender = "$($script:Email.Username)".Trim() }
    if ($sender -notmatch '^\S+@\S+$') { Write-Log "Email FAILED (${Status}: $ItemName): the 'Send from' address is missing or not valid."; $script:LastEmail = @{ At=(Get-Date); Ok=$false; Error="The 'Send from' address is missing or not valid."; Subject=$subjectLine }; $script:LastTestEmail = @{ Ok=$false; Error="The 'Send from' address is missing or not valid." }; $script:UiDirty = $true; return }

    $recipients = @($script:Email.To -split "[,;]" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    $params = @{
        SmtpServer  = $script:Email.SmtpServer
        Port        = [int]$script:Email.SmtpPort
        # Display name carries the app + machine, so the subject stays free for the status.
        From        = "`"Watchdog ($(($(Get-InstanceName)) -replace '["\\<>]', ''))`" <$sender>"
        To          = $recipients
        Subject     = $subjectLine
        Body        = $htmlBody
        BodyAsHtml  = $true
        UseSsl      = [bool]$script:Email.UseSSL
        ErrorAction = 'Stop'
    }
    if (-not [string]::IsNullOrWhiteSpace($script:Email.Username)) {
        $plain = Unprotect-ToPlainPassword $script:Email.EncryptedPassword
        if (-not [string]::IsNullOrEmpty($plain)) {
            $sec = ConvertTo-SecureString $plain -AsPlainText -Force
            $params.Credential = New-Object System.Management.Automation.PSCredential($script:Email.Username, $sec)
        } else {
            Write-Log "WARNING: username set but no password stored/decryptable - sending without auth."
        }
    }

    Start-AsyncMailSend -MailParams $params -SubjectLine $subjectLine -ItemId $ItemId -Kind $Kind -BatchItems $BatchItems
}

$script:LastTestEmail = $null; $script:LastSkipLog = $null
function Send-TestEmail {
    $d = [ordered]@{ "Sent at" = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); "Machine" = (Get-InstanceName) }
    Send-AlertEmail -Status "TEST" -ItemName "Watchdog" -Details $d -Note "If you can read this, your email settings are working." -Kind 'Test'
}

# ==================================================================
#  Check primitives  ->  @{ Status = 'Up'|'Down'|'Warning'; Detail = '...' }
# ==================================================================
function Test-ServiceUp { param([string]$Target)
    try {
        $svc = Get-Service -Name $Target -ErrorAction Stop
        if ($svc.Status -eq 'Running') { @{ Status='Up'; Detail="Running" } }
        else { @{ Status='Down'; Detail="Status: $($svc.Status)" } }
    } catch { @{ Status='Down'; Detail="Service not found" } }
}

function Test-ProcessUp { param([string]$Target)
    $name = $Target -replace '\.exe$',''
    $p = Get-Process -Name $name -ErrorAction SilentlyContinue
    if ($p) { @{ Status='Up'; Detail="$(@($p).Count) instance(s)" } } else { @{ Status='Down'; Detail="Not running" } }
}

function Test-PortUp { param([string]$HostName, [int]$Port, [int]$TimeoutMs = 4000)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $client.Connected) {
            @{ Status='Up'; Detail="Port $Port open" }
        } else { @{ Status='Down'; Detail="Port $Port not reachable" } }
    } catch { @{ Status='Down'; Detail=$_.Exception.Message } }
    finally { if ($client) { $client.Close() } }
}

function Test-PingUp { param([string]$Target, [int]$TimeoutMs = 3000)
    $p = New-Object System.Net.NetworkInformation.Ping
    try {
        $last = ""
        foreach ($try in 1..2) {     # one lost packet is normal; two in a row is a failure
            try {
                $r = $p.Send($Target, $TimeoutMs)
                if ("$($r.Status)" -eq 'Success') { return @{ Status='Up'; Detail="Reply in $($r.RoundtripTime) ms"; Ms=[int]$r.RoundtripTime } }
                $last = "$($r.Status)"
            } catch { $last = if ($_.Exception.InnerException -and $_.Exception.InnerException.InnerException) { $_.Exception.InnerException.InnerException.Message } else { $_.Exception.Message } }
        }
        return @{ Status='Down'; Detail="No reply ($last)" }
    } finally { $p.Dispose() }
}

function Test-DiskSpace { param([string]$Target, [int]$WarnPct = 15, [int]$CritPct = 5)
    $letter = ($Target.Trim().TrimEnd('\','/',':')).ToUpper() + ":"
    try { $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$letter'" -ErrorAction Stop }
    catch { return @{ Status='Down'; Detail="Could not read drive $letter - $($_.Exception.Message)" } }
    if (-not $disk -or -not $disk.Size) { return @{ Status='Down'; Detail="Drive $letter not found" } }
    $pct = [Math]::Round(100.0 * $disk.FreeSpace / $disk.Size, 1)
    $d = "{0}% free ({1:N0} GB of {2:N0} GB)" -f $pct, ($disk.FreeSpace / 1GB), ($disk.Size / 1GB)
    if ($pct -lt $CritPct) { return @{ Status='Down'; Detail=$d } }
    if ($pct -lt $WarnPct) { return @{ Status='Warning'; Detail=$d } }
    return @{ Status='Up'; Detail=$d }
}

function Test-UrlUp { param([string]$Url, [int]$ExpectedCode = 200, [int]$TimeoutSec = 10, [string]$Contains = "", [bool]$IgnoreCert = $false)
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
        $req.Method = "GET"; $req.Timeout = $TimeoutSec * 1000; $req.ReadWriteTimeout = $TimeoutSec * 1000
        $req.AllowAutoRedirect = $true; $req.MaximumAutomaticRedirections = 5; $req.KeepAlive = $false
        $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0) Watchdog"
        # Expecting a redirect code means the redirect itself is the answer.
        if ($ExpectedCode -ge 300 -and $ExpectedCode -lt 400) { $req.AllowAutoRedirect = $false }
        if ($IgnoreCert) {
            # Compiled on first use. A PowerShell script block can't be used here because the
            # callback may arrive on a thread that has no PowerShell engine attached.
            if (-not ('WatchdogTls' -as [type])) {
                try { Add-Type -TypeDefinition 'public static class WatchdogTls { public static readonly System.Net.Security.RemoteCertificateValidationCallback AcceptAll = delegate { return true; }; }' } catch { }
            }
            $req.ServerCertificateValidationCallback = ('WatchdogTls' -as [type])::AcceptAll
        }
        try { $resp = $req.GetResponse() }
        catch {
            $e = $_.Exception; while ($e -and $e -isnot [System.Net.WebException]) { $e = $e.InnerException }
            if ($e -and $e.Response) { $resp = $e.Response }     # 4xx/5xx still carry a status code
            else { if ($e) { throw $e } else { throw } }
        }
        $code = [int]$resp.StatusCode
        if ($code -ne $ExpectedCode) { return @{ Status='Down'; Detail="HTTP $code (expected $ExpectedCode)" } }
        if ($Contains) {
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $buf = New-Object char[] 1048576; $n = $reader.ReadBlock($buf, 0, $buf.Length); $reader.Dispose()
            if ((New-Object string($buf, 0, $n)).IndexOf($Contains, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
                return @{ Status='Down'; Detail="HTTP $code, but the page does not contain '$Contains'" }
            }
        }
        return @{ Status='Up'; Detail="HTTP $code" }
    } catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        return @{ Status='Down'; Detail=$e.Message }
    } finally { if ($resp) { $resp.Close() } }
}

function Resolve-HostPort { param([string]$InputText, [int]$DefaultPort = 443)
    $h = $InputText.Trim(); $port = $DefaultPort
    if ($h -match '^[a-zA-Z]+://') {
        try { $u = [uri]$h; $h = $u.Host; if ($u.Port -gt 0) { $port = $u.Port } } catch { }
    } elseif ($h -match '^(?<host>[^:/]+):(?<port>\d+)(/.*)?$') {
        $h = $Matches['host']; $port = [int]$Matches['port']
    }
    @{ HostName = ($h -replace '/.*$', ''); Port = $port }
}

function Test-CertExpiry { param([string]$Target, [int]$Port = 443, [int]$WarnDays = 60, [int]$TimeoutMs = 8000, [switch]$NoRetry)
    $hp = Resolve-HostPort -InputText $Target -DefaultPort $Port
    # This often runs once a day, so make sure one dropped connection isn't reported as an
    # outage that then stands until tomorrow.
    if (-not $NoRetry) {
        $first = Test-CertExpiry -Target $Target -Port $Port -WarnDays $WarnDays -TimeoutMs $TimeoutMs -NoRetry
        if ($null -ne $first.DaysLeft) { return $first }
        Start-Sleep -Seconds 3
    }
    $client = $null; $ssl = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($hp.HostName, $hp.Port, $null, $null)
        if (-not ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $client.Connected)) {
            return @{ Status='Down'; Detail="Cannot connect to $($hp.HostName):$($hp.Port)"; DaysLeft=$null }
        }
        # Bound the TLS handshake itself - AuthenticateAsClient is a blocking call with no
        # timeout parameter of its own, so a server that accepts the TCP connection but never
        # completes (or stalls mid-) the handshake could otherwise hang this check forever.
        $client.ReceiveTimeout = $TimeoutMs
        $client.SendTimeout = $TimeoutMs
        $ssl = New-Object System.Net.Security.SslStream($client.GetStream(), $false, ([System.Net.Security.RemoteCertificateValidationCallback]{ $true }))
        # Named protocols, because the default inside powershell.exe can be as old as TLS 1.0.
        $ssl.AuthenticateAsClient($hp.HostName, $null, [System.Security.Authentication.SslProtocols]'Tls,Tls11,Tls12', $false)
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 ($ssl.RemoteCertificate)
        $notAfter = $cert.NotAfter
        $daysLeft = [int]([Math]::Floor(($notAfter - (Get-Date)).TotalDays))
        $expStr = $notAfter.ToString("yyyy-MM-dd")
        if ($daysLeft -lt 0)            { return @{ Status='Down';    Detail="EXPIRED on $expStr"; DaysLeft=$daysLeft } }
        elseif ($daysLeft -le $WarnDays){ return @{ Status='Warning'; Detail="Expires in $daysLeft d ($expStr)"; DaysLeft=$daysLeft } }
        else                           { return @{ Status='Up';      Detail="Valid, $daysLeft d left ($expStr)"; DaysLeft=$daysLeft } }
    } catch {
        $x = $_.Exception; while ($x.InnerException) { $x = $x.InnerException }
        return @{ Status='Down'; Detail="TLS error: $($x.Message)"; DaysLeft=$null }
    } finally {
        if ($ssl)    { $ssl.Dispose() }
        if ($client) { $client.Close() }
    }
}

# ------------------------------------------------------------------
#  Rotating USB backup drive tracking
#  ---------------------------------------------------------------
#  Watches a drive letter (assumed reserved for whichever physical backup
#  drive is currently connected - set once via Disk Management) and tracks
#  how long it's been since a "rotation" was detected. A rotation is either:
#    (a) the drive going from disconnected to connected (a swap was observed), or
#    (b) the drive's volume serial number changing while it stayed present the
#        whole time (catches a fast swap that happened between two checks).
#  This is a stateful check - unlike the other Test-* functions it needs the
#  PREVIOUS check's results, passed in by the caller (Update-ItemCheck) from
#  item state, and returns the updated values for the caller to store back.
# ------------------------------------------------------------------
function Test-BackupDriveRotation {
    param(
        [string]$DriveLetter,
        [int]$WarnAfterDays = 7,
        [int]$AlertAfterDays = 10,
        $LastRotationTime = $null,
        $WasPresent = $null,
        [string]$LastSerial = "",
        $LastSeen = $null
    )
    $letter = ($DriveLetter.Trim().TrimEnd('\','/',':')).ToUpper() + ":"
    $disk = $null
    try { $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$letter'" -ErrorAction Stop }
    catch {
        # Windows couldn't answer. That says nothing about the drive, so change nothing -
        # treating it as "unplugged" would count as a swap on the next good check.
        if ($null -eq $LastRotationTime) { throw }
        $d = [Math]::Floor(((Get-Date) - $LastRotationTime).TotalDays)
        return @{ Status=$(if ($d -ge $AlertAfterDays) { 'Down' } elseif ($d -ge $WarnAfterDays) { 'Warning' } else { 'Up' }); Detail="Last rotated $d days ago (drive could not be read this time)"
                  NewLastRotationTime=$LastRotationTime; NewWasPresent=$WasPresent; NewSerial=$LastSerial; NewLastSeen=$LastSeen }
    }
    $isPresent = $null -ne $disk
    $serial = if ($disk -and $disk.VolumeSerialNumber) { "$($disk.VolumeSerialNumber)" } else { "" }

    $rotationDetected = $false
    if ($null -eq $LastRotationTime) {
        # First time this item has ever been checked - start the clock now rather than
        # immediately reporting it as overdue with nothing to compare against.
        $rotationDetected = $true
    } elseif ($isPresent -and ($WasPresent -eq $false)) {
        # Was disconnected, now connected - a drive was just swapped in. The exception is the
        # SAME drive coming back within half an hour: that's a loose cable or a restart.
        $sameDrive = $serial -and $serial -eq $LastSerial
        $brief = $LastSeen -and ((Get-Date) - $LastSeen).TotalMinutes -lt 30
        $rotationDetected = -not ($sameDrive -and $brief)
    } elseif ($isPresent -and $WasPresent -and $serial -and $LastSerial -and $serial -ne $LastSerial) {
        # Connected both times, but it's a different volume now - a swap happened
        # fast enough that the brief disconnect fell between two checks.
        $rotationDetected = $true
    }

    $newLastRotation = if ($rotationDetected) { Get-Date } else { $LastRotationTime }
    $daysSince = [Math]::Floor(((Get-Date) - $newLastRotation).TotalDays)
    $presenceNote = if ($isPresent) { "currently connected" } else { "currently disconnected" }

    $status = if ($daysSince -ge $AlertAfterDays) { 'Down' } elseif ($daysSince -ge $WarnAfterDays) { 'Warning' } else { 'Up' }
    $detail = if ($null -eq $LastRotationTime) { "Countdown started today ($presenceNote)" }
              elseif ($rotationDetected -and $daysSince -eq 0) { "Rotation detected today ($presenceNote)" }
              else { "Last rotated $daysSince day$(if($daysSince -ne 1){'s'}) ago ($presenceNote)" }
    if ($status -eq 'Down') { $detail = "OVERDUE - $detail" }
    elseif ($status -eq 'Warning') { $detail = "Getting overdue - $detail (expected every ~$WarnAfterDays days)" }

    @{
        Status = $status; Detail = $detail
        NewLastRotationTime = $newLastRotation; NewWasPresent = $isPresent
        NewSerial = $(if ($serial) { $serial } else { $LastSerial })     # remember it while unplugged, to recognise the same drive
        NewLastSeen = $(if ($isPresent) { Get-Date } else { $LastSeen })
    }
}

# ------------------------------------------------------------------
#  Hyper-V guest monitoring via PowerShell Direct (VMBus - no network)
# ------------------------------------------------------------------
function Get-ItemVMCredential { param($Item)
    if ([string]::IsNullOrWhiteSpace($Item.VMUsername)) { return $null }
    $plain = Unprotect-ToPlainPassword $Item.EncryptedVMPassword
    if ([string]::IsNullOrEmpty($plain)) { return $null }
    $sec = ConvertTo-SecureString $plain -AsPlainText -Force
    return (New-Object System.Management.Automation.PSCredential($Item.VMUsername, $sec))
}

function Test-VMService { param($VMName, $Cred, $ServiceName)
    if (-not $Cred) { return @{ Status='Down'; Detail="No guest credentials set" } }
    try {
        $r = Invoke-Command -VMName $VMName -Credential $Cred -ErrorAction Stop -ArgumentList $ServiceName -ScriptBlock {
            param($svc)
            $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
            if (-not $s) { return @{ Found=$false } }
            @{ Found=$true; Status="$($s.Status)" }
        }
        if (-not $r.Found) { return @{ Status='Down'; Detail="Service '$ServiceName' not found in $VMName" } }
        if ($r.Status -eq 'Running') { return @{ Status='Up'; Detail="Running in $VMName" } }
        return @{ Status='Down'; Detail="$($r.Status) in $VMName" }
    } catch {
        return @{ Status='Down'; Detail="PowerShell Direct to $VMName failed: $($_.Exception.Message)" }
    }
}

function Test-VMProcess { param($VMName, $Cred, $ProcName)
    if (-not $Cred) { return @{ Status='Down'; Detail="No guest credentials set" } }
    $name = $ProcName -replace '\.exe$',''
    try {
        $r = Invoke-Command -VMName $VMName -Credential $Cred -ErrorAction Stop -ArgumentList $name -ScriptBlock {
            param($pn)
            $p = Get-Process -Name $pn -ErrorAction SilentlyContinue
            @{ Count = @($p).Count }
        }
        if ($r.Count -gt 0) { return @{ Status='Up'; Detail="$($r.Count) instance(s) in $VMName" } }
        return @{ Status='Down'; Detail="'$ProcName' not running in $VMName" }
    } catch {
        return @{ Status='Down'; Detail="PowerShell Direct to $VMName failed: $($_.Exception.Message)" }
    }
}

# Checks whether a Hyper-V VM itself is powered on - a host-level operation, so unlike
# the guest checks above this needs no credentials at all, just the VM name.
function Test-VMState { param([string]$VMName)
    try {
        $vm = Get-VM -Name $VMName -ErrorAction Stop
        if ($vm.State -eq 'Running') { return @{ Status='Up'; Detail="Running" } }
        return @{ Status='Down'; Detail="State: $($vm.State)" }
    } catch {
        return @{ Status='Down'; Detail="VM '$VMName' not found or Hyper-V unavailable: $($_.Exception.Message)" }
    }
}

# -Manual means someone clicked Restart: a running service is then stopped and started again
# (an automatic restart only ever starts something that is stopped).
function Invoke-RestartAction { param($Item, [switch]$Manual)
    switch ($Item.Type) {
        "Service" {
            try {
                if ($Manual -and (Get-Service -Name $Item.Target -ErrorAction Stop).Status -eq 'Running') { Restart-Service -Name $Item.Target -Force -ErrorAction Stop; return @{ Ok=$true; Detail="Service restarted" } }
                Start-Service -Name $Item.Target -ErrorAction Stop; @{ Ok=$true; Detail="Service started" }
            }
            catch { @{ Ok=$false; Detail=$_.Exception.Message } }
        }
        "Process" {
            try {
                if ([string]::IsNullOrWhiteSpace($Item.ExePath)) { return @{ Ok=$false; Detail="No executable path set for restart" } }
                if ($Manual -and (Test-ProcessUp -Target $Item.Target).Status -eq 'Up') { return @{ Ok=$false; Detail="It is already running" } }
                $p = @{ FilePath = $Item.ExePath }
                if ($Item.Arguments)        { $p.ArgumentList     = $Item.Arguments }
                if ($Item.WorkingDirectory) { $p.WorkingDirectory = $Item.WorkingDirectory }

                if (-not [string]::IsNullOrWhiteSpace($Item.RunAsUser)) {
                    $plainPw = Unprotect-ToPlainPassword $Item.EncryptedRunAsPassword
                    if ([string]::IsNullOrEmpty($plainPw)) { return @{ Ok=$false; Detail="Run-as-user is set but no password is stored - re-enter it on this item" } }
                    $sec = ConvertTo-SecureString $plainPw -AsPlainText -Force
                    $p.Credential = New-Object System.Management.Automation.PSCredential($Item.RunAsUser, $sec)
                    # Windows PowerShell doesn't allow -WindowStyle together with -Credential,
                    # so a run-as-user restart may briefly show a window - a known limitation,
                    # not a bug. The account's real profile (and app data/tokens) still loads.
                    Start-Process @p -ErrorAction Stop
                    @{ Ok=$true; Detail="Start-Process issued as $($Item.RunAsUser)" }
                } else {
                    $p.WindowStyle = 'Hidden'
                    Start-Process @p -ErrorAction Stop
                    @{ Ok=$true; Detail="Start-Process issued (hidden)" }
                }
            } catch { @{ Ok=$false; Detail=$_.Exception.Message } }
        }
        "VMService" {
            $cred = Get-ItemVMCredential -Item $Item
            if (-not $cred) { return @{ Ok=$false; Detail="No guest credentials" } }
            try {
                Invoke-Command -VMName $Item.VMName -Credential $cred -ErrorAction Stop -ArgumentList $Item.Target -ScriptBlock {
                    param($svc) Start-Service -Name $svc -ErrorAction Stop
                }
                @{ Ok=$true; Detail="Start-Service issued inside $($Item.VMName)" }
            } catch { @{ Ok=$false; Detail=$_.Exception.Message } }
        }
        "VMProcess" {
            $cred = Get-ItemVMCredential -Item $Item
            if (-not $cred) { return @{ Ok=$false; Detail="No guest credentials" } }
            if ([string]::IsNullOrWhiteSpace($Item.ExePath)) { return @{ Ok=$false; Detail="No guest exe path set for restart" } }
            try {
                Invoke-Command -VMName $Item.VMName -Credential $cred -ErrorAction Stop -ArgumentList $Item.ExePath, $Item.Arguments -ScriptBlock {
                    param($exe,$argstr)
                    if ($argstr) { Start-Process -FilePath $exe -ArgumentList $argstr -WindowStyle Hidden } else { Start-Process -FilePath $exe -WindowStyle Hidden }
                }
                @{ Ok=$true; Detail="Start-Process issued inside $($Item.VMName) (hidden)" }
            } catch { @{ Ok=$false; Detail=$_.Exception.Message } }
        }
        "VMState" {
            try { Start-VM -Name $Item.Target -ErrorAction Stop; @{ Ok=$true; Detail="Start-VM issued" } }
            catch { @{ Ok=$false; Detail=$_.Exception.Message } }
        }
        default { @{ Ok=$false; Detail="Auto-restart not supported for type '$($Item.Type)'" } }
    }
}

# ==================================================================
#  Icons (built once; reused to avoid GDI handle leaks over long runtime)
# ==================================================================
function Initialize-Icons {
    foreach ($c in @('Green','Amber','Red','Gray')) {
        $bmp = New-Object System.Drawing.Bitmap 32,32
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $brush = New-Object System.Drawing.SolidBrush $script:Theme[$c]
        $pen   = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(50,50,50)), 1.5
        $g.FillEllipse($brush, 3, 3, 26, 26)
        $g.DrawEllipse($pen, 3, 3, 26, 26)
        $g.Dispose()
        $script:Icons[$c] = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    }
}

# ==================================================================
#  Startup registration
# ==================================================================
# Starts the tray window at login. This is a scheduled task rather than a "Run" registry
# entry because Watchdog needs admin rights, and a task can start with them without asking.
$script:TrayTaskName = "Watchdog Tray"
function Set-StartupRegistration { param([bool]$Enable)
    try {
        # Tidy up the registry entry that older versions used.
        $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        if (Get-ItemProperty -Path $runKey -Name "Watchdog" -ErrorAction SilentlyContinue) { Remove-ItemProperty -Path $runKey -Name "Watchdog" -Force -ErrorAction SilentlyContinue }

        $task = Get-ScheduledTask -TaskName $script:TrayTaskName -ErrorAction SilentlyContinue
        if (-not $Enable) { if ($task) { Unregister-ScheduledTask -TaskName $script:TrayTaskName -Confirm:$false -ErrorAction Stop; Write-Log "Start at login switched off." }; return }
        $sp = $script:SelfPath
        if ([string]::IsNullOrWhiteSpace($sp)) { Write-Log "Cannot set start at login: the script has no path (pasted?)."; return }
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action    = New-ScheduledTaskAction -Execute (Get-WinPowerShellPath) -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$sp`""
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $me
        $principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        try { $settings.ExecutionTimeLimit = 'PT0S' } catch { }
        Register-ScheduledTask -TaskName $script:TrayTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        if (-not $task) { Write-Log "Start at login switched on for $me." }
    } catch { Write-Log "Startup registration error: $($_.Exception.Message)" }
}

# Everything outside the program folder that Watchdog may have set up. Run by the uninstaller.
function Invoke-Cleanup {
    foreach ($t in @($script:BootTaskName, $script:TrayTaskName)) {
        try { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue } catch { }
        try { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    }
    try { Get-NetFirewallRule -DisplayName $script:WebRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue } catch { }
    foreach ($addr in @("0.0.0.0:$([int]$script:General.WebPort)", "[::]:$([int]$script:General.WebPort)")) {
        try { if ((Invoke-Netsh @('http','show','sslcert',"ipport=$addr")).Text -match [regex]::Escape($script:WebAppId)) { [void](Invoke-Netsh @('http','delete','sslcert',"ipport=$addr")) } } catch { }
    }
    try { Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq $script:WebCertName } | ForEach-Object { Remove-Item -LiteralPath $_.PSPath -Force -ErrorAction SilentlyContinue } } catch { }
}

# ==================================================================
#  Boot startup task (runs before/without user login, as SYSTEM, headless)
# ==================================================================
$script:BootTaskName = "Watchdog"

function Test-IsElevated {
    try {
        $p = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
        return $p.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-BootTaskState {
    # Returns 'Absent', or the task State ('Ready','Running','Disabled',...)
    try {
        $t = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
        return "$($t.State)"
    } catch { return "Absent" }
}
function Test-BootTaskExists { return ((Get-BootTaskState) -ne "Absent") }

# Canonical Windows PowerShell path (works even if the app was started under pwsh 7)
function Get-WinPowerShellPath {
    $p = Join-Path ([System.Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $p) { return $p }
    return (Join-Path $PSHOME 'powershell.exe')
}

# Runs a block of PowerShell as admin (UAC prompt if we're not already elevated).
# Returns $true if the elevated process exited 0.
function Invoke-Elevated { param([string]$Script)
    $psExe = Get-WinPowerShellPath
    $tmp = Join-Path $env:TEMP ("wd_" + [guid]::NewGuid().ToString('N') + ".ps1")
    Set-Content -Path $tmp -Value $Script -Encoding UTF8
    try {
        $argList = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$tmp`""
        if (Test-IsElevated) {
            $p = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru -WindowStyle Hidden
        } else {
            $p = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru
        }
        return ($p.ExitCode -eq 0)
    } catch {
        Write-Log "Elevated command failed/cancelled: $($_.Exception.Message)"
        return $false
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Test-CanInstall {
    # Install needs a real script file on disk (won't work if pasted into a console).
    return (-not [string]::IsNullOrWhiteSpace($script:SelfPath)) -and (Test-Path $script:SelfPath)
}

# GUI side: launches the (elevated) install routine, then verifies the task exists.
function Install-BootTask {
    if (-not (Test-CanInstall)) { Write-Log "Install needs the script saved as a .ps1 file (it was pasted/typed, so it has no path)."; return $false }

    $resultPath = Join-Path $script:ConfigDir "install-result.txt"
    try { if (Test-Path $resultPath) { Remove-Item $resultPath -Force -ErrorAction SilentlyContinue } } catch { }

    $psExe = Get-WinPowerShellPath
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$($script:SelfPath)`" -InstallTask"
    try {
        if (Test-IsElevated) { $p = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru }
        else                 { $p = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru }
    } catch {
        Write-Log "Install launch failed/cancelled: $($_.Exception.Message)"; return $false
    }
    Start-Sleep -Milliseconds 500

    $result = ""
    try { if (Test-Path $resultPath) { $result = (Get-Content $resultPath -Raw).Trim() } } catch { }

    if (Test-BootTaskExists) {
        Write-Log "Startup task installed and verified (runs as SYSTEM). Script deployed to $($script:DeployedPs1)"
        return $true
    }
    Write-Log "Startup task NOT created. Installer said: $result"
    return $false
}

# Runs elevated (via -InstallTask). Copies the script to C:\Watchdog and registers a
# task that runs as SYSTEM at every boot - no password needed and, unlike a per-user
# task, it's completely unaffected if your Windows account password ever changes.
function Invoke-TaskInstall {
    $resultPath = Join-Path $script:ConfigDir "install-result.txt"
    try {
        if (-not (Test-Path $script:InstallDir)) { New-Item -ItemType Directory -Path $script:InstallDir -Force | Out-Null }

        $src = $script:SelfPath
        if ($src -and (Test-Path $src) -and ($src -ne $script:DeployedPs1)) {
            Copy-Item -LiteralPath $src -Destination $script:DeployedPs1 -Force
        }
        if (-not (Test-Path $script:DeployedPs1)) { "ERROR: could not create $($script:DeployedPs1)" | Set-Content $resultPath -Encoding UTF8; return }

        # This script runs as SYSTEM, so only administrators may change it. A folder made
        # straight under C:\ normally lets every signed-in user edit what's inside.
        & "$env:SystemRoot\System32\icacls.exe" $script:InstallDir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" /Q 2>&1 | Out-Null

        $psExe = Get-WinPowerShellPath
        Import-Module ScheduledTasks -ErrorAction SilentlyContinue
        $action  = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -NonInteractive -File `"$($script:DeployedPs1)`" -Headless"
        # At boot, and a check every 5 minutes that it is still running. If it is, Windows
        # skips the extra start (IgnoreNew); if it ever crashed, this brings it back.
        $triggers = @(New-ScheduledTaskTrigger -AtStartup)
        try { $triggers += New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5) -ErrorAction Stop } catch { }
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
        try { $settings.ExecutionTimeLimit = 'PT0S' } catch { }

        Register-ScheduledTask -TaskName $script:BootTaskName -Action $action -Trigger $triggers `
            -User 'SYSTEM' -RunLevel Highest -Settings $settings -Force | Out-Null
        try { Start-ScheduledTask -TaskName $script:BootTaskName } catch { }
        "OK" | Set-Content $resultPath -Encoding UTF8
    } catch {
        try { "ERROR: $($_.Exception.Message)" | Set-Content $resultPath -Encoding UTF8 } catch { }
    }
}

function Remove-BootTask {
    $remover = @"
`$ErrorActionPreference = 'SilentlyContinue'
Stop-ScheduledTask   -TaskName '$($script:BootTaskName)'
Unregister-ScheduledTask -TaskName '$($script:BootTaskName)' -Confirm:`$false
exit 0
"@
    Invoke-Elevated -Script $remover | Out-Null
    Start-Sleep -Milliseconds 300
    if (-not (Test-BootTaskExists)) { Write-Log "Boot startup task removed."; return $true }
    Write-Log "Boot task still present after remove attempt."
    return $false
}

# ==================================================================
#  Pickers
# ==================================================================
# Rounded corners via a clipping region - standard lightweight WinForms technique.
function Set-RoundedRegion {
    param($Control, [int]$Radius)
    if ($Control.Width -le 0 -or $Control.Height -le 0) { return }
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $Radius * 2; $w = $Control.Width; $h = $Control.Height
    if ($w -le $d -or $h -le $d) { $d = [Math]::Max(2, [Math]::Min($w,$h) - 1) }
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($w-$d, 0, $d, $d, 270, 90)
    $path.AddArc($w-$d, $h-$d, $d, $d, 0, 90)
    $path.AddArc(0, $h-$d, $d, $d, 90, 90)
    $path.CloseFigure()
    $old = $Control.Region
    $Control.Region = New-Object System.Drawing.Region($path)
    if ($old) { $old.Dispose() }
    $path.Dispose()
}

# Flat-styled button. WinForms honours custom colours once FlatStyle is Flat, which is
# what lets the dark footer keep matching buttons instead of stock grey ones.
function Set-FlatButton {
    param($Button, [switch]$Dark, [switch]$Primary)
    $Button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $Button.Font = $script:BaseFont
    if ($Primary) {
        $Button.BackColor = $script:Theme.Accent; $Button.ForeColor = [System.Drawing.Color]::White
        $Button.FlatAppearance.BorderSize = 0
        $Button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(72,155,236)
    } elseif ($Dark) {
        $Button.BackColor = [System.Drawing.Color]::FromArgb(45,51,61); $Button.ForeColor = [System.Drawing.Color]::FromArgb(226,229,233)
        $Button.FlatAppearance.BorderSize = 1
        $Button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(62,69,80)
        $Button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(58,65,77)
    } else {
        $Button.BackColor = [System.Drawing.Color]::White; $Button.ForeColor = $script:Theme.Text
        $Button.FlatAppearance.BorderSize = 1
        $Button.FlatAppearance.BorderColor = $script:Theme.CardBorder
        $Button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(243,245,248)
    }
}

# Control.DoubleBuffered is protected, so it can only be set by reflection. Without it
# every container repaints directly to screen, which is what makes dragging the window
# edge feel laggy once the item list is owner-drawn.
function Set-DoubleBuffered { param($Control)
    try {
        $prop = [System.Windows.Forms.Control].GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic)
        if ($prop) { $prop.SetValue($Control, $true, $null) }
    } catch { }
}

# Owner-drawing the item list means these are built for every cell on every repaint.
# At ~10 columns x N rows x each resize tick that is a lot of GDI churn, so they are
# created once here and reused (deliberately never disposed - they live for the app).
$script:Draw = @{}
function Initialize-DrawCache {
    if ($script:Draw.Ready) { return }
    $sf = New-Object System.Drawing.StringFormat
    $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
    $sf.FormatFlags   = [System.Drawing.StringFormatFlags]::NoWrap
    $sf.Trimming      = [System.Drawing.StringTrimming]::EllipsisCharacter
    $script:Draw = @{
        Ready       = $true
        Fmt         = $sf
        MutedBrush  = New-Object System.Drawing.SolidBrush($script:Theme.TextMuted)
        PanelBrush  = New-Object System.Drawing.SolidBrush($script:Theme.Panel)
        BorderPen   = New-Object System.Drawing.Pen($script:Theme.CardBorder)
        HairlinePen = New-Object System.Drawing.Pen($script:Theme.RowHairline)
        SelBrush    = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(226,238,251))
        Badge       = @{}
        FlagsLeft   = [System.Windows.Forms.TextFormatFlags]'Left,VerticalCenter,SingleLine,EndEllipsis,NoPrefix,PreserveGraphicsClipping'
        FlagsMid    = [System.Windows.Forms.TextFormatFlags]'HorizontalCenter,VerticalCenter,SingleLine,EndEllipsis,NoPrefix,PreserveGraphicsClipping'
    }
}

# Fills a rounded rectangle - used for the status badges drawn inside the item list.
function Fill-RoundedRect {
    param($Graphics, $Rect, [int]$Radius, $Brush)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $Radius*2; $x=$Rect.X; $y=$Rect.Y; $w=$Rect.Width; $h=$Rect.Height
    if ($w -le $d -or $h -le $d) { $d = [Math]::Max(2,[Math]::Min($w,$h)-1) }
    $path.AddArc($x,$y,$d,$d,180,90); $path.AddArc($x+$w-$d,$y,$d,$d,270,90)
    $path.AddArc($x+$w-$d,$y+$h-$d,$d,$d,0,90); $path.AddArc($x,$y+$h-$d,$d,$d,90,90)
    $path.CloseFigure()
    $Graphics.FillPath($Brush,$path); $path.Dispose()
}

# Badge colours, dot colour and row tint for each status.
$script:StatusVisuals = $null
function Get-StatusVisuals { param([string]$Status)
    if (-not $script:StatusVisuals) {
        # Built once: this runs for every cell on every repaint.
        $mk = { param($bg,$fg,$dot,$row)
            @{ PillBrush=New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($bg[0],$bg[1],$bg[2])); PillFg=[System.Drawing.Color]::FromArgb($fg[0],$fg[1],$fg[2])
               DotBrush=New-Object System.Drawing.SolidBrush($dot); RowBrush=New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($row[0],$row[1],$row[2])) } }
        $script:StatusVisuals = @{
            "Up"       = & $mk @(225,245,238) @(15,110,86) $script:Theme.Green @(255,255,255)
            "Down"     = & $mk @(252,235,235) @(163,45,45) $script:Theme.Red   @(255,250,250)
            "Warning"  = & $mk @(250,238,218) @(133,79,11) $script:Theme.Amber @(255,252,244)
            "Disabled" = & $mk @(241,239,232) @(68,68,65)  ([System.Drawing.Color]::FromArgb(180,178,169)) @(255,255,255)
            "Other"    = & $mk @(238,240,243) @(90,96,104) $script:Theme.Gray  @(255,255,255)
        }
    }
    if ($script:StatusVisuals.ContainsKey($Status)) { return $script:StatusVisuals[$Status] }
    return $script:StatusVisuals["Other"]
}

# One Up/Warning/Down/Disabled count card: white box, thin coloured left accent,
# small caption, large value. Returns the card and its value label.
function New-MetricCard {
    param([int]$X, [int]$Y, [int]$W, [int]$H, [string]$Caption, $AccentColor)
    $card = New-Object System.Windows.Forms.Panel
    $card.Location = New-Object System.Drawing.Point($X,$Y); $card.Size = New-Object System.Drawing.Size($W,$H)
    $card.BackColor = [System.Drawing.Color]::White
    $card.Add_Paint({
        param($sender,$e)
        $pen = New-Object System.Drawing.Pen($script:Theme.CardBorder)
        $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width-1, $sender.Height-1)
        $pen.Dispose()
    })
    $strip = New-Object System.Windows.Forms.Panel; $strip.Dock="Left"; $strip.Width=3; $strip.BackColor=$AccentColor
    $cap = New-Object System.Windows.Forms.Label; $cap.Text=$Caption; $cap.ForeColor=$script:Theme.TextMuted; $cap.Font=$script:MicroFont
    $cap.Location=New-Object System.Drawing.Point(14,10); $cap.AutoSize=$true
    $val = New-Object System.Windows.Forms.Label; $val.Text="0"; $val.ForeColor=$script:Theme.Text; $val.Font=$script:MetricFont
    $val.Location=New-Object System.Drawing.Point(13,26); $val.AutoSize=$true
    $card.Controls.AddRange(@($strip,$cap,$val))
    return @{ Card=$card; ValueLabel=$val }
}

# Builds one settings section: a bold heading, a muted one-line description, and a
# bordered box to drop the controls into. Returns the box so the caller fills it.
function New-SettingsSection {
    param($Parent, [int]$X, [int]$Y, [int]$W, [int]$BoxHeight, [string]$Title, [string]$Description)
    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text = $Title; $lblTitle.Font = $script:BoldFont; $lblTitle.ForeColor = $script:Theme.Text
    $lblTitle.Location = New-Object System.Drawing.Point($X, $Y); $lblTitle.AutoSize = $true
    $descY = $Y + 18
    $boxY = $Y + 18
    if ($Description) {
        $lblDesc = New-Object System.Windows.Forms.Label
        $lblDesc.Text = $Description; $lblDesc.Font = $script:BaseFont; $lblDesc.ForeColor = $script:Theme.TextMuted
        $lblDesc.Location = New-Object System.Drawing.Point($X, $descY); $lblDesc.AutoSize = $true
        $Parent.Controls.Add($lblDesc)
        $boxY = $Y + 38
    }
    $box = New-Object System.Windows.Forms.Panel
    $box.Location = New-Object System.Drawing.Point($X, $boxY)
    $box.Size = New-Object System.Drawing.Size($W, $BoxHeight)
    $box.BackColor = [System.Drawing.Color]::White
    $box.Add_Paint({
        param($sender,$e)
        $pen = New-Object System.Drawing.Pen($script:Theme.CardBorder)
        $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width-1, $sender.Height-1)
        $pen.Dispose()
    })
    $Parent.Controls.Add($lblTitle); $Parent.Controls.Add($box)
    return $box
}


function Show-ListPicker { param([string]$Title, [array]$Columns, [System.Collections.IEnumerable]$Rows)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title; $dlg.Size = New-Object System.Drawing.Size(540, 480)
    $dlg.StartPosition = "CenterParent"; $dlg.Font = $script:BaseFont
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.MultiSelect = $false
    $lv.Location = New-Object System.Drawing.Point(12,12); $lv.Size = New-Object System.Drawing.Size(500,380)
    $lv.Anchor = "Top,Bottom,Left,Right"
    foreach ($c in $Columns) { [void]$lv.Columns.Add($c.Name, $c.Width) }
    foreach ($r in $Rows) {
        $item = New-Object System.Windows.Forms.ListViewItem([string]$r[0])
        for ($i=1; $i -lt $r.Count; $i++) { [void]$item.SubItems.Add([string]$r[$i]) }
        [void]$lv.Items.Add($item)
    }
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = "Select"; $ok.Size = New-Object System.Drawing.Size(90,30)
    $ok.Location = New-Object System.Drawing.Point(330,402); $ok.Anchor="Bottom,Right"
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = "Cancel"; $cancel.Size = New-Object System.Drawing.Size(90,30)
    $cancel.Location = New-Object System.Drawing.Point(422,402); $cancel.Anchor="Bottom,Right"
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $lv.Add_DoubleClick({ $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK; $dlg.Close() })
    $dlg.Controls.AddRange(@($lv,$ok,$cancel)); $dlg.AcceptButton=$ok; $dlg.CancelButton=$cancel
    $picked = $null
    if (($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) -and $lv.SelectedItems.Count -gt 0) { $picked = $lv.SelectedItems[0].Text }
    $dlg.Dispose()
    return $picked
}

function Show-ServicePicker {
    $rows = @()
    try { Get-Service | Sort-Object DisplayName | ForEach-Object { $rows += ,@($_.Name, $_.DisplayName, "$($_.Status)") } } catch { }
    Show-ListPicker -Title "Select a Windows Service" -Columns @(@{Name="Name";Width=150},@{Name="Display Name";Width=230},@{Name="Status";Width=90}) -Rows $rows
}
function Show-ProcessPicker {
    $rows = @()
    try { Get-Process | Sort-Object Name | Group-Object Name | ForEach-Object { $rows += ,@($_.Name, "$($_.Count)") } } catch { }
    Show-ListPicker -Title "Select a Running Process" -Columns @(@{Name="Process Name";Width=260},@{Name="Instances";Width=100}) -Rows $rows
}

function Show-DrivePicker {
    $rows = @()
    try {
        Get-CimInstance Win32_LogicalDisk | Sort-Object DeviceID | ForEach-Object {
            $typeLabel = switch ([int]$_.DriveType) { 2{"Removable"} 3{"Fixed"} 4{"Network"} 5{"CD/DVD"} default{"Other"} }
            $label = if ($_.VolumeName) { $_.VolumeName } else { "(no label)" }
            $rows += ,@($_.DeviceID, $label, $typeLabel)
        }
    } catch { }
    Show-ListPicker -Title "Select a Drive" -Columns @(@{Name="Drive";Width=80},@{Name="Volume Label";Width=220},@{Name="Type";Width=100}) -Rows $rows
}

function Show-VMPicker {
    $rows = @()
    try {
        Get-VM -ErrorAction Stop | Sort-Object Name | ForEach-Object { $rows += ,@($_.Name, "$($_.State)") }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Couldn't list VMs. Make sure the Hyper-V role and Hyper-V PowerShell module are installed on this host, and that you're running as an administrator.`r`n`r`nYou can also just type the VM name.","Hyper-V not available","OK","Warning")|Out-Null
        return $null
    }
    if ($rows.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show("No VMs found on this host.","Hyper-V","OK","Information")|Out-Null; return $null }
    Show-ListPicker -Title "Select a Hyper-V VM" -Columns @(@{Name="VM Name";Width=300},@{Name="State";Width=100}) -Rows $rows
}

function Show-VMServicePicker { param([string]$VMName,$Cred)
    $rows = @()
    try {
        $svcs = Invoke-Command -VMName $VMName -Credential $Cred -ErrorAction Stop -ScriptBlock {
            Get-Service | Sort-Object DisplayName | Select-Object Name, DisplayName, Status
        }
        foreach ($s in $svcs) { $rows += ,@($s.Name, $s.DisplayName, "$($s.Status)") }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Couldn't reach $VMName over PowerShell Direct:`r`n$($_.Exception.Message)`r`n`r`nCheck the VM is running, the guest is Windows Server 2016+/Win10+, and the guest credentials are correct.","VM query failed","OK","Warning")|Out-Null
        return $null
    }
    Show-ListPicker -Title "Select a service inside $VMName" -Columns @(@{Name="Name";Width=150},@{Name="Display Name";Width=230},@{Name="Status";Width=90}) -Rows $rows
}

# ==================================================================
#  Add / Edit item dialog
# ==================================================================
function Show-ItemEditor { param($Existing)
    $isEdit = $null -ne $Existing
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = if ($isEdit) { "Edit Monitored Item" } else { "Add Monitored Item" }
    $dlg.Size = New-Object System.Drawing.Size(580, 700)   # grows to 868 when Advanced is expanded
    $dlg.StartPosition = "CenterParent"; $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false; $dlg.Font = $script:BaseFont
    $dlg.AutoScroll = $true
    $dlg.Height = [Math]::Min(700, [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Height)

    $grpBasics = New-Object System.Windows.Forms.GroupBox
    $grpBasics.Text = "  Basics  "; $grpBasics.Location = New-Object System.Drawing.Point(15,10)
    $grpBasics.Size = New-Object System.Drawing.Size(540,150)

    $lblName = New-Object System.Windows.Forms.Label; $lblName.Text="Friendly name:"; $lblName.Location=New-Object System.Drawing.Point(15,30); $lblName.AutoSize=$true
    $txtName = New-Object System.Windows.Forms.TextBox; $txtName.Location=New-Object System.Drawing.Point(160,27); $txtName.Size=New-Object System.Drawing.Size(360,24)

    $lblType = New-Object System.Windows.Forms.Label; $lblType.Text="Monitor type:"; $lblType.Location=New-Object System.Drawing.Point(15,65); $lblType.AutoSize=$true
    $cmbType = New-Object System.Windows.Forms.ComboBox; $cmbType.DropDownStyle="DropDownList"; $cmbType.Location=New-Object System.Drawing.Point(160,62); $cmbType.Size=New-Object System.Drawing.Size(220,24)
    # VM Service/Process (PowerShell Direct into a Hyper-V guest) are gated behind the
    # "Experimental Settings" toggle on the General tab - they're more complex than the
    # other checks and not everyone needs them. If you're editing an item that already
    # uses one of these types, it stays available in the list regardless of the toggle,
    # so an existing item never becomes uneditable just because the setting changed later.
    $typeList = @("Windows Service","Process","TCP Port","Ping","HTTP(S) URL","TLS Certificate","Disk Space")
    $editingHiddenVMType = $isEdit -and ($Existing.Type -eq "VMService" -or $Existing.Type -eq "VMProcess")
    if ($script:General.ExperimentalFeaturesEnabled -or $editingHiddenVMType) {
        $typeList += @("VM Service (Hyper-V)","VM Process (Hyper-V)")
    }
    $typeList += @("VM State (Hyper-V)","Backup Drive Rotation")
    [void]$cmbType.Items.AddRange($typeList)

    $lblInterval = New-Object System.Windows.Forms.Label; $lblInterval.Text="Check every (seconds):"; $lblInterval.Location=New-Object System.Drawing.Point(15,102); $lblInterval.AutoSize=$true
    $numInterval = New-Object System.Windows.Forms.NumericUpDown; $numInterval.Minimum=5; $numInterval.Maximum=86400; $numInterval.Value=60; $numInterval.Location=New-Object System.Drawing.Point(160,99); $numInterval.Size=New-Object System.Drawing.Size(90,24)
    $chkEnabled = New-Object System.Windows.Forms.CheckBox; $chkEnabled.Text="Enabled"; $chkEnabled.Location=New-Object System.Drawing.Point(300,101); $chkEnabled.AutoSize=$true; $chkEnabled.Checked=$true

    $grpBasics.Controls.AddRange(@($lblName,$txtName,$lblType,$cmbType,$lblInterval,$numInterval,$chkEnabled))

    $grpTarget = New-Object System.Windows.Forms.GroupBox
    $grpTarget.Text = "  Target  "; $grpTarget.Location = New-Object System.Drawing.Point(15,170)
    $grpTarget.Size = New-Object System.Drawing.Size(540,255)

    $pnlService = New-Object System.Windows.Forms.Panel; $pnlService.Location=New-Object System.Drawing.Point(10,22); $pnlService.Size=New-Object System.Drawing.Size(520,150)
    $lblSvc = New-Object System.Windows.Forms.Label; $lblSvc.Text="Service name:"; $lblSvc.Location=New-Object System.Drawing.Point(5,8); $lblSvc.AutoSize=$true
    $txtSvc = New-Object System.Windows.Forms.TextBox; $txtSvc.Location=New-Object System.Drawing.Point(150,5); $txtSvc.Size=New-Object System.Drawing.Size(250,24)
    $btnSvc = New-Object System.Windows.Forms.Button; $btnSvc.Text="Browse..."; $btnSvc.Location=New-Object System.Drawing.Point(410,4); $btnSvc.Size=New-Object System.Drawing.Size(95,26)
    $btnSvc.Add_Click({ $s = Show-ServicePicker; if ($s) { $txtSvc.Text = $s } })
    $pnlService.Controls.AddRange(@($lblSvc,$txtSvc,$btnSvc))

    $pnlProcess = New-Object System.Windows.Forms.Panel; $pnlProcess.Location=New-Object System.Drawing.Point(10,22); $pnlProcess.Size=New-Object System.Drawing.Size(520,225)
    $lblPn = New-Object System.Windows.Forms.Label; $lblPn.Text="Process name:"; $lblPn.Location=New-Object System.Drawing.Point(5,8); $lblPn.AutoSize=$true
    $txtPn = New-Object System.Windows.Forms.TextBox; $txtPn.Location=New-Object System.Drawing.Point(150,5); $txtPn.Size=New-Object System.Drawing.Size(250,24)
    $btnPn = New-Object System.Windows.Forms.Button; $btnPn.Text="Browse..."; $btnPn.Location=New-Object System.Drawing.Point(410,4); $btnPn.Size=New-Object System.Drawing.Size(95,26)
    $btnPn.Add_Click({ $s = Show-ProcessPicker; if ($s) { $txtPn.Text = $s } })
    $lblExe = New-Object System.Windows.Forms.Label; $lblExe.Text="Exe path (restart):"; $lblExe.Location=New-Object System.Drawing.Point(5,42); $lblExe.AutoSize=$true
    $txtExe = New-Object System.Windows.Forms.TextBox; $txtExe.Location=New-Object System.Drawing.Point(150,39); $txtExe.Size=New-Object System.Drawing.Size(250,24)
    $btnExe = New-Object System.Windows.Forms.Button; $btnExe.Text="Browse..."; $btnExe.Location=New-Object System.Drawing.Point(410,38); $btnExe.Size=New-Object System.Drawing.Size(95,26)
    $btnExe.Add_Click({ $ofd = New-Object System.Windows.Forms.OpenFileDialog; $ofd.Filter="Executables (*.exe)|*.exe|All files (*.*)|*.*"; if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtExe.Text = $ofd.FileName } })
    $lblArgs = New-Object System.Windows.Forms.Label; $lblArgs.Text="Arguments:"; $lblArgs.Location=New-Object System.Drawing.Point(5,76); $lblArgs.AutoSize=$true
    $txtArgs = New-Object System.Windows.Forms.TextBox; $txtArgs.Location=New-Object System.Drawing.Point(150,73); $txtArgs.Size=New-Object System.Drawing.Size(355,24)
    $lblWd = New-Object System.Windows.Forms.Label; $lblWd.Text="Working dir:"; $lblWd.Location=New-Object System.Drawing.Point(5,110); $lblWd.AutoSize=$true
    $txtWd = New-Object System.Windows.Forms.TextBox; $txtWd.Location=New-Object System.Drawing.Point(150,107); $txtWd.Size=New-Object System.Drawing.Size(355,24)
    $lblRunAsUser = New-Object System.Windows.Forms.Label; $lblRunAsUser.Text="Run as user (optional):"; $lblRunAsUser.Location=New-Object System.Drawing.Point(5,144); $lblRunAsUser.AutoSize=$true
    $txtRunAsUser = New-Object System.Windows.Forms.TextBox; $txtRunAsUser.Location=New-Object System.Drawing.Point(150,141); $txtRunAsUser.Size=New-Object System.Drawing.Size(200,24)
    $lblRunAsPass = New-Object System.Windows.Forms.Label; $lblRunAsPass.Text="Password:"; $lblRunAsPass.Location=New-Object System.Drawing.Point(360,144); $lblRunAsPass.AutoSize=$true
    $txtRunAsPass = New-Object System.Windows.Forms.TextBox; $txtRunAsPass.Location=New-Object System.Drawing.Point(425,141); $txtRunAsPass.Size=New-Object System.Drawing.Size(80,24); $txtRunAsPass.UseSystemPasswordChar=$true
    $txtRunAsPass.Add_TextChanged({ param($s,$e) $s.Tag=$null })
    $lblRunAsHint = New-Object System.Windows.Forms.Label
    $lblRunAsHint.Text = "Leave blank to run as whatever account Watchdog itself runs as (e.g. SYSTEM via the`r`nStartup Task). Set this to fix apps whose login is tied to a specific account (e.g. Plex)."
    $lblRunAsHint.ForeColor = $script:Theme.Gray; $lblRunAsHint.Location = New-Object System.Drawing.Point(5,172); $lblRunAsHint.AutoSize=$true
    $pnlProcess.Controls.AddRange(@($lblPn,$txtPn,$btnPn,$lblExe,$txtExe,$btnExe,$lblArgs,$txtArgs,$lblWd,$txtWd,$lblRunAsUser,$txtRunAsUser,$lblRunAsPass,$txtRunAsPass,$lblRunAsHint))

    $pnlPort = New-Object System.Windows.Forms.Panel; $pnlPort.Location=New-Object System.Drawing.Point(10,22); $pnlPort.Size=New-Object System.Drawing.Size(520,120)
    $lblH = New-Object System.Windows.Forms.Label; $lblH.Text="Host / IP:"; $lblH.Location=New-Object System.Drawing.Point(5,8); $lblH.AutoSize=$true
    $txtH = New-Object System.Windows.Forms.TextBox; $txtH.Location=New-Object System.Drawing.Point(150,5); $txtH.Size=New-Object System.Drawing.Size(250,24); $txtH.Text="localhost"
    $lblP = New-Object System.Windows.Forms.Label; $lblP.Text="Port:"; $lblP.Location=New-Object System.Drawing.Point(5,44); $lblP.AutoSize=$true
    $numP = New-Object System.Windows.Forms.NumericUpDown; $numP.Minimum=1; $numP.Maximum=65535; $numP.Value=443; $numP.Location=New-Object System.Drawing.Point(150,41); $numP.Size=New-Object System.Drawing.Size(90,24)
    $pnlPort.Controls.AddRange(@($lblH,$txtH,$lblP,$numP))

    $pnlUrl = New-Object System.Windows.Forms.Panel; $pnlUrl.Location=New-Object System.Drawing.Point(10,22); $pnlUrl.Size=New-Object System.Drawing.Size(520,140)
    $lblU = New-Object System.Windows.Forms.Label; $lblU.Text="URL:"; $lblU.Location=New-Object System.Drawing.Point(5,8); $lblU.AutoSize=$true
    $txtU = New-Object System.Windows.Forms.TextBox; $txtU.Location=New-Object System.Drawing.Point(150,5); $txtU.Size=New-Object System.Drawing.Size(355,24); $txtU.Text="https://"
    $lblEc = New-Object System.Windows.Forms.Label; $lblEc.Text="Expected HTTP status:"; $lblEc.Location=New-Object System.Drawing.Point(5,44); $lblEc.AutoSize=$true
    $numEc = New-Object System.Windows.Forms.NumericUpDown; $numEc.Minimum=100; $numEc.Maximum=599; $numEc.Value=200; $numEc.Location=New-Object System.Drawing.Point(180,41); $numEc.Size=New-Object System.Drawing.Size(80,24)
    $lblToL = New-Object System.Windows.Forms.Label; $lblToL.Text="Timeout (sec):"; $lblToL.Location=New-Object System.Drawing.Point(290,44); $lblToL.AutoSize=$true
    $numTo = New-Object System.Windows.Forms.NumericUpDown; $numTo.Minimum=1; $numTo.Maximum=120; $numTo.Value=10; $numTo.Location=New-Object System.Drawing.Point(400,41); $numTo.Size=New-Object System.Drawing.Size(70,24)
    $lblUc = New-Object System.Windows.Forms.Label; $lblUc.Text="Page must contain:"; $lblUc.Location=New-Object System.Drawing.Point(5,80); $lblUc.AutoSize=$true
    $txtUc = New-Object System.Windows.Forms.TextBox; $txtUc.Location=New-Object System.Drawing.Point(150,77); $txtUc.Size=New-Object System.Drawing.Size(355,24)
    $lblUcH = New-Object System.Windows.Forms.Label; $lblUcH.Text="Optional. Catches a site that answers but shows an error page."; $lblUcH.ForeColor=$script:Theme.TextMuted; $lblUcH.Location=New-Object System.Drawing.Point(150,104); $lblUcH.AutoSize=$true
    $chkUi = New-Object System.Windows.Forms.CheckBox; $chkUi.Text="Ignore certificate errors (for internal sites with a self-signed certificate)"; $chkUi.Location=New-Object System.Drawing.Point(8,130); $chkUi.AutoSize=$true
    $pnlUrl.Size = New-Object System.Drawing.Size(520,165)
    $pnlUrl.Controls.AddRange(@($lblU,$txtU,$lblEc,$numEc,$lblToL,$numTo,$lblUc,$txtUc,$lblUcH,$chkUi))

    $pnlPing = New-Object System.Windows.Forms.Panel; $pnlPing.Location=New-Object System.Drawing.Point(10,22); $pnlPing.Size=New-Object System.Drawing.Size(520,60)
    $lblPi = New-Object System.Windows.Forms.Label; $lblPi.Text="Host / IP:"; $lblPi.Location=New-Object System.Drawing.Point(5,8); $lblPi.AutoSize=$true
    $txtPi = New-Object System.Windows.Forms.TextBox; $txtPi.Location=New-Object System.Drawing.Point(150,5); $txtPi.Size=New-Object System.Drawing.Size(250,24)
    $pnlPing.Controls.AddRange(@($lblPi,$txtPi))

    $pnlDisk = New-Object System.Windows.Forms.Panel; $pnlDisk.Location=New-Object System.Drawing.Point(10,22); $pnlDisk.Size=New-Object System.Drawing.Size(520,120)
    $lblDs = New-Object System.Windows.Forms.Label; $lblDs.Text="Drive letter:"; $lblDs.Location=New-Object System.Drawing.Point(5,8); $lblDs.AutoSize=$true
    $txtDs = New-Object System.Windows.Forms.TextBox; $txtDs.Location=New-Object System.Drawing.Point(150,5); $txtDs.Size=New-Object System.Drawing.Size(80,24); $txtDs.Text="C:"
    $btnDs = New-Object System.Windows.Forms.Button; $btnDs.Text="Browse..."; $btnDs.Location=New-Object System.Drawing.Point(240,4); $btnDs.Size=New-Object System.Drawing.Size(95,26)
    $btnDs.Add_Click({ $s = Show-DrivePicker; if ($s) { $txtDs.Text = $s } })
    $lblDw = New-Object System.Windows.Forms.Label; $lblDw.Text="Warn when free space is below (%):"; $lblDw.Location=New-Object System.Drawing.Point(5,44); $lblDw.AutoSize=$true
    $numDw = New-Object System.Windows.Forms.NumericUpDown; $numDw.Minimum=1; $numDw.Maximum=99; $numDw.Value=15; $numDw.Location=New-Object System.Drawing.Point(260,41); $numDw.Size=New-Object System.Drawing.Size(70,24)
    $lblDc = New-Object System.Windows.Forms.Label; $lblDc.Text="Treat as critical below (%):"; $lblDc.Location=New-Object System.Drawing.Point(5,80); $lblDc.AutoSize=$true
    $numDc = New-Object System.Windows.Forms.NumericUpDown; $numDc.Minimum=0; $numDc.Maximum=98; $numDc.Value=5; $numDc.Location=New-Object System.Drawing.Point(260,77); $numDc.Size=New-Object System.Drawing.Size(70,24)
    $pnlDisk.Controls.AddRange(@($lblDs,$txtDs,$btnDs,$lblDw,$numDw,$lblDc,$numDc))

    $pnlCert = New-Object System.Windows.Forms.Panel; $pnlCert.Location=New-Object System.Drawing.Point(10,22); $pnlCert.Size=New-Object System.Drawing.Size(520,140)
    $lblCu = New-Object System.Windows.Forms.Label; $lblCu.Text="URL or hostname:"; $lblCu.Location=New-Object System.Drawing.Point(5,8); $lblCu.AutoSize=$true
    $txtCu = New-Object System.Windows.Forms.TextBox; $txtCu.Location=New-Object System.Drawing.Point(150,5); $txtCu.Size=New-Object System.Drawing.Size(355,24); $txtCu.Text="https://"
    $lblCp = New-Object System.Windows.Forms.Label; $lblCp.Text="Port:"; $lblCp.Location=New-Object System.Drawing.Point(5,44); $lblCp.AutoSize=$true
    $numCp = New-Object System.Windows.Forms.NumericUpDown; $numCp.Minimum=1; $numCp.Maximum=65535; $numCp.Value=443; $numCp.Location=New-Object System.Drawing.Point(150,41); $numCp.Size=New-Object System.Drawing.Size(90,24)
    $lblCw = New-Object System.Windows.Forms.Label; $lblCw.Text="Warn this many days before expiry:"; $lblCw.Location=New-Object System.Drawing.Point(5,80); $lblCw.AutoSize=$true
    $numCw = New-Object System.Windows.Forms.NumericUpDown; $numCw.Minimum=1; $numCw.Maximum=730; $numCw.Value=60; $numCw.Location=New-Object System.Drawing.Point(240,77); $numCw.Size=New-Object System.Drawing.Size(90,24)
    $pnlCert.Controls.AddRange(@($lblCu,$txtCu,$lblCp,$numCp,$lblCw,$numCw))

    $pnlBackupDrive = New-Object System.Windows.Forms.Panel; $pnlBackupDrive.Location=New-Object System.Drawing.Point(10,22); $pnlBackupDrive.Size=New-Object System.Drawing.Size(520,175)
    $lblBd = New-Object System.Windows.Forms.Label; $lblBd.Text="Drive letter:"; $lblBd.Location=New-Object System.Drawing.Point(5,8); $lblBd.AutoSize=$true
    $txtBd = New-Object System.Windows.Forms.TextBox; $txtBd.Location=New-Object System.Drawing.Point(150,5); $txtBd.Size=New-Object System.Drawing.Size(80,24); $txtBd.Text="E:"
    $btnBd = New-Object System.Windows.Forms.Button; $btnBd.Text="Browse..."; $btnBd.Location=New-Object System.Drawing.Point(240,4); $btnBd.Size=New-Object System.Drawing.Size(95,26)
    $btnBd.Add_Click({ $s = Show-DrivePicker; if ($s) { $txtBd.Text = $s } })
    $lblBdWarn = New-Object System.Windows.Forms.Label; $lblBdWarn.Text="Expected rotation every (days):"; $lblBdWarn.Location=New-Object System.Drawing.Point(5,44); $lblBdWarn.AutoSize=$true
    $numBdWarn = New-Object System.Windows.Forms.NumericUpDown; $numBdWarn.Minimum=1; $numBdWarn.Maximum=365; $numBdWarn.Value=7; $numBdWarn.Location=New-Object System.Drawing.Point(240,41); $numBdWarn.Size=New-Object System.Drawing.Size(80,24)
    $lblBdAlert = New-Object System.Windows.Forms.Label; $lblBdAlert.Text="Treat as seriously overdue after (days):"; $lblBdAlert.Location=New-Object System.Drawing.Point(5,80); $lblBdAlert.AutoSize=$true
    $numBdAlert = New-Object System.Windows.Forms.NumericUpDown; $numBdAlert.Minimum=1; $numBdAlert.Maximum=365; $numBdAlert.Value=10; $numBdAlert.Location=New-Object System.Drawing.Point(240,77); $numBdAlert.Size=New-Object System.Drawing.Size(80,24)
    $lblBdHint = New-Object System.Windows.Forms.Label
    $lblBdHint.Text = "Works best if every rotation drive is set to mount at this SAME letter (Disk`r`nManagement > change drive letter). Watchdog detects a swap whenever the drive`r`ngoes offline and a drive reconnects here - resetting the countdown automatically."
    $lblBdHint.ForeColor = $script:Theme.Gray; $lblBdHint.Location = New-Object System.Drawing.Point(5,112); $lblBdHint.AutoSize=$true
    $pnlBackupDrive.Controls.AddRange(@($lblBd,$txtBd,$btnBd,$lblBdWarn,$numBdWarn,$lblBdAlert,$numBdAlert,$lblBdHint))

    # VM (Hyper-V PowerShell Direct) panel - used for both VM Service and VM Process
    $pnlVM = New-Object System.Windows.Forms.Panel; $pnlVM.Location=New-Object System.Drawing.Point(10,22); $pnlVM.Size=New-Object System.Drawing.Size(520,225)
    $lblVMn = New-Object System.Windows.Forms.Label; $lblVMn.Text="VM name:"; $lblVMn.Location=New-Object System.Drawing.Point(5,8); $lblVMn.AutoSize=$true
    $txtVMn = New-Object System.Windows.Forms.TextBox; $txtVMn.Location=New-Object System.Drawing.Point(150,5); $txtVMn.Size=New-Object System.Drawing.Size(250,24)
    $btnVMn = New-Object System.Windows.Forms.Button; $btnVMn.Text="Browse..."; $btnVMn.Location=New-Object System.Drawing.Point(410,4); $btnVMn.Size=New-Object System.Drawing.Size(95,26)
    $btnVMn.Add_Click({ $s = Show-VMPicker; if ($s) { $txtVMn.Text = $s } })
    $lblVMu = New-Object System.Windows.Forms.Label; $lblVMu.Text="Guest username:"; $lblVMu.Location=New-Object System.Drawing.Point(5,42); $lblVMu.AutoSize=$true
    $txtVMu = New-Object System.Windows.Forms.TextBox; $txtVMu.Location=New-Object System.Drawing.Point(150,39); $txtVMu.Size=New-Object System.Drawing.Size(250,24)
    $lblVMp = New-Object System.Windows.Forms.Label; $lblVMp.Text="Guest password:"; $lblVMp.Location=New-Object System.Drawing.Point(5,76); $lblVMp.AutoSize=$true
    $txtVMp = New-Object System.Windows.Forms.TextBox; $txtVMp.Location=New-Object System.Drawing.Point(150,73); $txtVMp.Size=New-Object System.Drawing.Size(250,24); $txtVMp.UseSystemPasswordChar=$true
    $lblVMt = New-Object System.Windows.Forms.Label; $lblVMt.Text="Service/Process name:"; $lblVMt.Location=New-Object System.Drawing.Point(5,110); $lblVMt.AutoSize=$true
    $txtVMt = New-Object System.Windows.Forms.TextBox; $txtVMt.Location=New-Object System.Drawing.Point(150,107); $txtVMt.Size=New-Object System.Drawing.Size(250,24)
    $btnVMt = New-Object System.Windows.Forms.Button; $btnVMt.Text="Browse..."; $btnVMt.Location=New-Object System.Drawing.Point(410,106); $btnVMt.Size=New-Object System.Drawing.Size(95,26)
    $btnVMt.Add_Click({
        if ([string]::IsNullOrWhiteSpace($txtVMn.Text) -or [string]::IsNullOrWhiteSpace($txtVMu.Text) -or [string]::IsNullOrWhiteSpace($txtVMp.Text)) {
            [System.Windows.Forms.MessageBox]::Show("Enter the VM name, guest username and guest password first.","Need details","OK","Information")|Out-Null; return
        }
        $sec = ConvertTo-SecureString $txtVMp.Text -AsPlainText -Force
        $cred = New-Object System.Management.Automation.PSCredential($txtVMu.Text, $sec)
        $sel = Show-VMServicePicker -VMName $txtVMn.Text -Cred $cred
        if ($sel) { $txtVMt.Text = $sel }
    })
    $lblVMe = New-Object System.Windows.Forms.Label; $lblVMe.Text="Guest exe path (restart):"; $lblVMe.Location=New-Object System.Drawing.Point(5,144); $lblVMe.AutoSize=$true
    $txtVMe = New-Object System.Windows.Forms.TextBox; $txtVMe.Location=New-Object System.Drawing.Point(150,141); $txtVMe.Size=New-Object System.Drawing.Size(355,24)
    $lblVMa = New-Object System.Windows.Forms.Label; $lblVMa.Text="Guest arguments:"; $lblVMa.Location=New-Object System.Drawing.Point(5,178); $lblVMa.AutoSize=$true
    $txtVMa = New-Object System.Windows.Forms.TextBox; $txtVMa.Location=New-Object System.Drawing.Point(150,175); $txtVMa.Size=New-Object System.Drawing.Size(355,24)
    $lblVMhint = New-Object System.Windows.Forms.Label; $lblVMhint.Text="Uses Hyper-V PowerShell Direct (VMBus) - no network. Guest must be running."; $lblVMhint.ForeColor=$script:Theme.Gray; $lblVMhint.Location=New-Object System.Drawing.Point(5,203); $lblVMhint.AutoSize=$true
    $pnlVM.Controls.AddRange(@($lblVMn,$txtVMn,$btnVMn,$lblVMu,$txtVMu,$lblVMp,$txtVMp,$lblVMt,$txtVMt,$btnVMt,$lblVMe,$txtVMe,$lblVMa,$txtVMa,$lblVMhint))

    $pnlVMState = New-Object System.Windows.Forms.Panel; $pnlVMState.Location=New-Object System.Drawing.Point(10,22); $pnlVMState.Size=New-Object System.Drawing.Size(520,90)
    $lblVSn = New-Object System.Windows.Forms.Label; $lblVSn.Text="VM name:"; $lblVSn.Location=New-Object System.Drawing.Point(5,8); $lblVSn.AutoSize=$true
    $txtVSn = New-Object System.Windows.Forms.TextBox; $txtVSn.Location=New-Object System.Drawing.Point(150,5); $txtVSn.Size=New-Object System.Drawing.Size(250,24)
    $btnVSn = New-Object System.Windows.Forms.Button; $btnVSn.Text="Browse..."; $btnVSn.Location=New-Object System.Drawing.Point(410,4); $btnVSn.Size=New-Object System.Drawing.Size(95,26)
    $btnVSn.Add_Click({ $s = Show-VMPicker; if ($s) { $txtVSn.Text = $s } })
    $lblVShint = New-Object System.Windows.Forms.Label
    $lblVShint.Text = "Checks whether the VM itself is powered on (host-level - no guest credentials`r`nneeded). ""Auto-restart"" below starts the VM if it's found off."
    $lblVShint.ForeColor = $script:Theme.Gray; $lblVShint.Location = New-Object System.Drawing.Point(5,42); $lblVShint.AutoSize=$true
    $pnlVMState.Controls.AddRange(@($lblVSn,$txtVSn,$btnVSn,$lblVShint))

    $grpTarget.Controls.AddRange(@($pnlPing,$pnlDisk,$pnlService,$pnlProcess,$pnlPort,$pnlUrl,$pnlCert,$pnlVM,$pnlBackupDrive,$pnlVMState))

    $grpAlert = New-Object System.Windows.Forms.GroupBox
    $grpAlert.Text = "  When it goes down  "; $grpAlert.Location = New-Object System.Drawing.Point(15,435)
    $grpAlert.Size = New-Object System.Drawing.Size(540,122)

    $lblFt = New-Object System.Windows.Forms.Label; $lblFt.Text="Email me after"; $lblFt.Location=New-Object System.Drawing.Point(15,26); $lblFt.AutoSize=$true
    $numFt = New-Object System.Windows.Forms.NumericUpDown; $numFt.Minimum=1; $numFt.Maximum=100; $numFt.Value=3; $numFt.Location=New-Object System.Drawing.Point(330,23); $numFt.Size=New-Object System.Drawing.Size(70,24)
    $lblFtU = New-Object System.Windows.Forms.Label; $lblFtU.Text="failed checks"; $lblFtU.ForeColor=$script:Theme.TextMuted; $lblFtU.Location=New-Object System.Drawing.Point(408,26); $lblFtU.AutoSize=$true

    $chkAuto = New-Object System.Windows.Forms.CheckBox; $chkAuto.Text="Try to restart it automatically"; $chkAuto.Location=New-Object System.Drawing.Point(15,58); $chkAuto.AutoSize=$true
    $chkRec = New-Object System.Windows.Forms.CheckBox; $chkRec.Text="Email me again when it recovers"; $chkRec.Location=New-Object System.Drawing.Point(15,88); $chkRec.AutoSize=$true; $chkRec.Checked=$true

    $grpAlert.Controls.AddRange(@($lblFt,$numFt,$lblFtU,$chkAuto,$chkRec))

    # ---- Collapsible advanced block -------------------------------------
    # Rarely-touched settings start hidden; the dialog grows/shrinks around them so the
    # common case (add a service, accept the defaults) stays a short form.
    $btnAdv = New-Object System.Windows.Forms.Button
    $btnAdv.Text = "  $([char]0x25B8)  Advanced - repeat interval, restart attempts, run as a different user"
    $btnAdv.Location = New-Object System.Drawing.Point(15,566); $btnAdv.Size = New-Object System.Drawing.Size(540,30)
    $btnAdv.TextAlign = "MiddleLeft"; $btnAdv.FlatStyle = "Flat"; $btnAdv.BackColor = [System.Drawing.Color]::White
    $btnAdv.FlatAppearance.BorderColor = $script:Theme.CardBorder

    $pnlAdv = New-Object System.Windows.Forms.Panel
    $pnlAdv.Location = New-Object System.Drawing.Point(15,600); $pnlAdv.Size = New-Object System.Drawing.Size(540,168)
    $pnlAdv.Visible = $false

    $lblRa = New-Object System.Windows.Forms.Label; $lblRa.Text="Max restart attempts"; $lblRa.Location=New-Object System.Drawing.Point(6,8); $lblRa.AutoSize=$true
    $numRa = New-Object System.Windows.Forms.NumericUpDown; $numRa.Minimum=0; $numRa.Maximum=50; $numRa.Value=3; $numRa.Location=New-Object System.Drawing.Point(315,5); $numRa.Size=New-Object System.Drawing.Size(70,24)

    $lblRn = New-Object System.Windows.Forms.Label; $lblRn.Text="Re-notify while still down"; $lblRn.Location=New-Object System.Drawing.Point(6,40); $lblRn.AutoSize=$true
    $numRn = New-Object System.Windows.Forms.NumericUpDown; $numRn.Minimum=0; $numRn.Maximum=10080; $numRn.Value=0; $numRn.Location=New-Object System.Drawing.Point(315,37); $numRn.Size=New-Object System.Drawing.Size(70,24)
    $lblRnU = New-Object System.Windows.Forms.Label; $lblRnU.Text="minutes  (0 = tell me once)"; $lblRnU.ForeColor=$script:Theme.TextMuted; $lblRnU.Location=New-Object System.Drawing.Point(393,40); $lblRnU.AutoSize=$true

    $lblAutoWarn = New-Object System.Windows.Forms.Label
    $lblAutoWarn.Text = "If the startup task runs as SYSTEM, an auto-restarted process runs as SYSTEM too - a`r`nseparate Windows profile. Apps whose login is tied to your own account (e.g. Plex) may`r`nshow as unauthorised. Set 'Run as user' under Target above to fix it for just this item."
    $lblAutoWarn.ForeColor = $script:Theme.TextMuted
    $lblAutoWarn.Location = New-Object System.Drawing.Point(6,106); $lblAutoWarn.AutoSize=$true
    $lblSl = New-Object System.Windows.Forms.Label; $lblSl.Text="Warn if slower than (URL, port, ping)"; $lblSl.Location=New-Object System.Drawing.Point(6,72); $lblSl.AutoSize=$true
    $numSl = New-Object System.Windows.Forms.NumericUpDown; $numSl.Minimum=0; $numSl.Maximum=60000; $numSl.Value=0; $numSl.Location=New-Object System.Drawing.Point(315,69); $numSl.Size=New-Object System.Drawing.Size(70,24)
    $lblSlU = New-Object System.Windows.Forms.Label; $lblSlU.Text="ms  (0 = off)"; $lblSlU.ForeColor=$script:Theme.TextMuted; $lblSlU.Location=New-Object System.Drawing.Point(393,72); $lblSlU.AutoSize=$true

    $pnlAdv.Controls.AddRange(@($lblRa,$numRa,$lblRn,$numRn,$lblRnU,$lblSl,$numSl,$lblSlU,$lblAutoWarn))

    # Held in a script-scoped bag so the toggle handler never depends on locals.
    $script:ItemDlg = @{ Dlg=$dlg; PnlAdv=$pnlAdv; BtnAdv=$btnAdv; BtnOk=$null; BtnCancel=$null }
    $btnAdv.Add_Click({
        $open = -not $script:ItemDlg.PnlAdv.Visible
        $script:ItemDlg.PnlAdv.Visible = $open
        $arrow = if ($open) { [char]0x25BE } else { [char]0x25B8 }
        $script:ItemDlg.BtnAdv.Text = "  $arrow  Advanced - repeat interval, restart attempts, run as a different user"
        $btnY = if ($open) { 778 } else { 610 }
        $script:ItemDlg.BtnOk.Top = $btnY
        $script:ItemDlg.BtnCancel.Top = $btnY
        $script:ItemDlg.BtnTest.Top = $btnY
        # On a short screen the dialog stops at the screen edge and scrolls instead.
        $max = [System.Windows.Forms.Screen]::FromControl($script:ItemDlg.Dlg).WorkingArea
        $script:ItemDlg.Dlg.AutoScrollPosition = New-Object System.Drawing.Point(0,0)
        $script:ItemDlg.Dlg.Height = [Math]::Min($(if ($open) { 868 } else { 700 }), $max.Height)
        if ($script:ItemDlg.Dlg.Bottom -gt $max.Bottom) { $script:ItemDlg.Dlg.Top = [Math]::Max($max.Top, $max.Bottom - $script:ItemDlg.Dlg.Height) }
    })

    $btnOk = New-Object System.Windows.Forms.Button; $btnOk.Text = if ($isEdit) { "Save Changes" } else { "Add Item" }
    $btnOk.Location=New-Object System.Drawing.Point(320,610); $btnOk.Size=New-Object System.Drawing.Size(130,34)
    $btnCancel = New-Object System.Windows.Forms.Button; $btnCancel.Text="Cancel"; $btnCancel.Location=New-Object System.Drawing.Point(460,610); $btnCancel.Size=New-Object System.Drawing.Size(95,34)
    $btnTestCheck = New-Object System.Windows.Forms.Button; $btnTestCheck.Text="Test this check"; $btnTestCheck.Location=New-Object System.Drawing.Point(15,610); $btnTestCheck.Size=New-Object System.Drawing.Size(130,34)
    $script:ItemDlg.BtnOk = $btnOk; $script:ItemDlg.BtnCancel = $btnCancel; $script:ItemDlg.BtnTest = $btnTestCheck

    # Runs the check once against whatever is currently typed in, without saving. Catches
    # a mistyped service name or drive letter immediately instead of at the first
    # scheduled check. Uses the same Invoke-SingleCheck the monitoring loop uses.
    $btnTestCheck.Add_Click({
        $typeCode = switch ($cmbType.SelectedItem) { "Windows Service"{"Service"} "Process"{"Process"} "TCP Port"{"Port"} "Ping"{"Ping"} "Disk Space"{"Disk"} "HTTP(S) URL"{"Url"} "TLS Certificate"{"Cert"} "VM Service (Hyper-V)"{"VMService"} "VM Process (Hyper-V)"{"VMProcess"} "VM State (Hyper-V)"{"VMState"} "Backup Drive Rotation"{"BackupDrive"} }
        $target = switch ($typeCode) { "Service"{$txtSvc.Text.Trim()} "Process"{$txtPn.Text.Trim()} "Port"{$txtH.Text.Trim()} "Ping"{$txtPi.Text.Trim()} "Disk"{$txtDs.Text.Trim()} "Url"{$txtU.Text.Trim()} "Cert"{$txtCu.Text.Trim()} "VMService"{$txtVMt.Text.Trim()} "VMProcess"{$txtVMt.Text.Trim()} "VMState"{$txtVSn.Text.Trim()} "BackupDrive"{$txtBd.Text.Trim()} }
        if ([string]::IsNullOrWhiteSpace($target)) {
            [System.Windows.Forms.MessageBox]::Show("Fill in the target first, then test.","Nothing to test","OK","Information")|Out-Null; return
        }
        $encVMpwTest = if ($isEdit) { $Existing.EncryptedVMPassword } else { "" }
        if (($typeCode -eq "VMService" -or $typeCode -eq "VMProcess") -and $txtVMp.Tag -ne "unchanged") { $encVMpwTest = Protect-PlainPassword $txtVMp.Text }
        $tempItem = Normalize-Item ([PSCustomObject]@{
            Id=[guid]::NewGuid().ToString(); Name="test"; Type=$typeCode; Target=$target
            HostName=$txtH.Text.Trim(); Port=$(if ($typeCode -eq "Cert") { [int]$numCp.Value } else { [int]$numP.Value })
            Url=$txtU.Text.Trim(); ExpectedStatusCode=[int]$numEc.Value; TimeoutSeconds=[int]$numTo.Value
            CertWarnDays=[int]$numCw.Value; UrlContains=$txtUc.Text.Trim(); IgnoreCertErrors=$chkUi.Checked; DiskWarnPct=[int]$numDw.Value; DiskCritPct=[int]$numDc.Value
            VMName=$txtVMn.Text.Trim(); VMUsername=$txtVMu.Text.Trim(); EncryptedVMPassword=$encVMpwTest
            WarnAfterDays=[int]$numBdWarn.Value; AlertAfterDays=[int]$numBdAlert.Value
        })
        # Blank state - a one-off test has no previous check to compare against.
        $tempState = @{ LastRotationTime=$null; DriveWasPresent=$null; LastDriveSerial="" }
        $script:ItemDlg.BtnTest.Enabled = $false
        $script:ItemDlg.BtnTest.Text = "Testing..."
        try {
            $res = Invoke-SingleCheck -Item $tempItem -State $tempState
            $icon = switch ($res.Status) { "Up" { "Information" } "Warning" { "Warning" } default { "Error" } }
            $head = switch ($res.Status) { "Up" { "Looks good" } "Warning" { "Reachable, with a warning" } default { "That didn't work" } }
            [System.Windows.Forms.MessageBox]::Show("$($res.Detail)", $head, "OK", $icon) | Out-Null
        } catch {
            [System.Windows.Forms.MessageBox]::Show("$($_.Exception.Message)", "Test failed", "OK", "Error") | Out-Null
        } finally {
            $script:ItemDlg.BtnTest.Enabled = $true
            $script:ItemDlg.BtnTest.Text = "Test this check"
        }
    })
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $dlg.Controls.AddRange(@($grpBasics,$grpTarget,$grpAlert,$btnAdv,$pnlAdv,$btnTestCheck,$btnOk,$btnCancel)); $dlg.CancelButton=$btnCancel; $dlg.AcceptButton=$btnOk

    $updatePanels = {
        $pnlPing.Visible=$false; $pnlDisk.Visible=$false; $pnlService.Visible=$false; $pnlProcess.Visible=$false; $pnlPort.Visible=$false; $pnlUrl.Visible=$false; $pnlCert.Visible=$false; $pnlVM.Visible=$false; $pnlBackupDrive.Visible=$false; $pnlVMState.Visible=$false
        switch ($cmbType.SelectedItem) {
            "Windows Service"       { $pnlService.Visible=$true }
            "Process"               { $pnlProcess.Visible=$true }
            "TCP Port"              { $pnlPort.Visible=$true }
            "Ping"                  { $pnlPing.Visible=$true }
            "Disk Space"            { $pnlDisk.Visible=$true }
            "HTTP(S) URL"           { $pnlUrl.Visible=$true }
            "TLS Certificate"       { $pnlCert.Visible=$true }
            "VM Service (Hyper-V)"  { $pnlVM.Visible=$true }
            "VM Process (Hyper-V)"  { $pnlVM.Visible=$true }
            "VM State (Hyper-V)"    { $pnlVMState.Visible=$true }
            "Backup Drive Rotation" { $pnlBackupDrive.Visible=$true }
        }
        # In the shared VM panel, guest exe/args are only relevant for VM Process restart
        $isVMProc = ($cmbType.SelectedItem -eq "VM Process (Hyper-V)")
        $lblVMe.Visible=$isVMProc; $txtVMe.Visible=$isVMProc; $lblVMa.Visible=$isVMProc; $txtVMa.Visible=$isVMProc
        if ($cmbType.SelectedItem -eq "VM Service (Hyper-V)" -or $cmbType.SelectedItem -eq "VM Process (Hyper-V)") {
            $lblVMt.Text = if ($isVMProc) { "Process name:" } else { "Service name:" }
        }
        $canRestart = ($cmbType.SelectedItem -in @("Windows Service","Process","VM Service (Hyper-V)","VM Process (Hyper-V)","VM State (Hyper-V)"))
        $chkAuto.Enabled=$canRestart; $numRa.Enabled=$canRestart
        if (-not $canRestart) { $chkAuto.Checked=$false }

        # Every monitor type defaults to "notify once" (0 = don't repeat) - re-notifying
        # every few minutes for a routine outage would be unwanted noise for most setups.
        # A cert defaults to a weekly nudge (it can sit in its warning window for weeks);
        # a backup drive rotation defaults to a daily nudge (more urgent - someone needs
        # to physically act on it). Only auto-adjust brand new items still on the
        # untouched default, so editing an existing item never silently overwrites a value
        # someone already chose.
        if ($cmbType.SelectedItem -eq "TLS Certificate") {
            $lblRn.Text = "Re-notify while still expiring soon"
            if (-not $isEdit -and ([int]$numRn.Value -eq 0 -or [int]$numRn.Value -eq 1440)) { $numRn.Value = 10080 }
        } elseif ($cmbType.SelectedItem -eq "Backup Drive Rotation" -or $cmbType.SelectedItem -eq "Disk Space") {
            $lblRn.Text = if ($cmbType.SelectedItem -eq "Disk Space") { "Re-notify while still low" } else { "Re-notify while still overdue" }
            if (-not $isEdit -and ([int]$numRn.Value -eq 0 -or [int]$numRn.Value -eq 10080)) { $numRn.Value = 1440 }
        } else {
            $lblRn.Text = "Re-notify while still down"
            if (-not $isEdit -and ([int]$numRn.Value -eq 10080 -or [int]$numRn.Value -eq 1440)) { $numRn.Value = 0 }
        }

        # Check interval: local Service/Process/Port checks are essentially free (a
        # sub-millisecond local API call), so they default fast. A TLS check does a real
        # handshake against the target and a cert's expiry only ever changes once, months
        # away - checking that every 60 seconds is pure waste, so it defaults to once a
        # day. Hyper-V VM checks open a real PowerShell Direct session each time, so they
        # get a more conservative default too. A backup drive presence check is cheap but
        # doesn't need to be constant either. Only auto-adjust while the field still holds
        # one of these recognized defaults, and never on an existing edited item.
        $knownIntervalDefaults = @(30, 60, 86400, 120, 300)
        if (-not $isEdit -and [int]$numInterval.Value -in $knownIntervalDefaults) {
            $numInterval.Value = switch ($cmbType.SelectedItem) {
                "Windows Service"       { 30 }
                "Process"               { 30 }
                "TCP Port"              { 60 }
                "Ping"                  { 60 }
                "Disk Space"            { 300 }
                "HTTP(S) URL"           { 60 }
                "TLS Certificate"       { 86400 }
                "VM Service (Hyper-V)"  { 120 }
                "VM Process (Hyper-V)"  { 120 }
                "VM State (Hyper-V)"    { 30 }
                "Backup Drive Rotation" { 300 }
                default                 { 60 }
            }
        }

        # Consecutive failures before emailing: with a daily/periodic check like Cert or
        # Backup Drive Rotation, waiting for 3 confirmations before alerting would mean
        # waiting several extra check cycles to report something already overdue/expired.
        # Both default to reporting on the first failed check instead.
        if (-not $isEdit) {
            $wantsOne = ($cmbType.SelectedItem -eq "TLS Certificate" -or $cmbType.SelectedItem -eq "Backup Drive Rotation")
            if ($wantsOne -and [int]$numFt.Value -eq 3) { $numFt.Value = 1 }
            elseif (-not $wantsOne -and [int]$numFt.Value -eq 1) { $numFt.Value = 3 }
        }
    }
    $cmbType.Add_SelectedIndexChanged($updatePanels)

    if ($isEdit) {
        $txtName.Text=$Existing.Name; $chkEnabled.Checked=[bool]$Existing.Enabled
        $numInterval.Value=[Math]::Max(5,[int]$Existing.CheckIntervalSec)
        $chkAuto.Checked=[bool]$Existing.AutoRestart; $numRa.Value=[int]$Existing.RestartAttempts
        $numFt.Value=[int]$Existing.FailuresBeforeEmail; $numRn.Value=[int]$Existing.RenotifyMinutes
        $chkRec.Checked=[bool]$Existing.SendRecoveryEmail; $numSl.Value=[int]$Existing.WarnResponseMs
        switch ($Existing.Type) {
            "Service" { $cmbType.SelectedItem="Windows Service"; $txtSvc.Text=$Existing.Target }
            "Process" { $cmbType.SelectedItem="Process"; $txtPn.Text=$Existing.Target; $txtExe.Text=$Existing.ExePath; $txtArgs.Text=$Existing.Arguments; $txtWd.Text=$Existing.WorkingDirectory; $txtRunAsUser.Text=$Existing.RunAsUser; if ($Existing.EncryptedRunAsPassword) { $txtRunAsPass.Text="********"; $txtRunAsPass.Tag="unchanged" } }
            "Port"    { $cmbType.SelectedItem="TCP Port"; $txtH.Text=$Existing.HostName; $numP.Value=[int]$Existing.Port }
            "Ping"    { $cmbType.SelectedItem="Ping"; $txtPi.Text=$Existing.Target }
            "Disk"    { $cmbType.SelectedItem="Disk Space"; $txtDs.Text=$Existing.Target; $numDw.Value=[int]$Existing.DiskWarnPct; $numDc.Value=[int]$Existing.DiskCritPct }
            "Url"     { $cmbType.SelectedItem="HTTP(S) URL"; $txtUc.Text=$Existing.UrlContains; $chkUi.Checked=[bool]$Existing.IgnoreCertErrors; $txtU.Text=$Existing.Url; $numEc.Value=[int]$Existing.ExpectedStatusCode; $numTo.Value=[int]$Existing.TimeoutSeconds }
            "Cert"    { $cmbType.SelectedItem="TLS Certificate"; $txtCu.Text=$Existing.Target; $numCp.Value=[int]$Existing.Port; $numCw.Value=[int]$Existing.CertWarnDays }
            "BackupDrive" { $cmbType.SelectedItem="Backup Drive Rotation"; $txtBd.Text=$Existing.Target; $numBdWarn.Value=[int]$Existing.WarnAfterDays; $numBdAlert.Value=[int]$Existing.AlertAfterDays }
            "VMService" { $cmbType.SelectedItem="VM Service (Hyper-V)"; $txtVMn.Text=$Existing.VMName; $txtVMu.Text=$Existing.VMUsername; $txtVMt.Text=$Existing.Target; if ($Existing.EncryptedVMPassword) { $txtVMp.Text="********"; $txtVMp.Tag="unchanged" } }
            "VMProcess" { $cmbType.SelectedItem="VM Process (Hyper-V)"; $txtVMn.Text=$Existing.VMName; $txtVMu.Text=$Existing.VMUsername; $txtVMt.Text=$Existing.Target; $txtVMe.Text=$Existing.ExePath; $txtVMa.Text=$Existing.Arguments; if ($Existing.EncryptedVMPassword) { $txtVMp.Text="********"; $txtVMp.Tag="unchanged" } }
            "VMState" { $cmbType.SelectedItem="VM State (Hyper-V)"; $txtVSn.Text=$Existing.Target }
        }
    } else { $cmbType.SelectedIndex = 0 }
    $txtVMp.Add_TextChanged({ param($s,$e) $s.Tag=$null })
    & $updatePanels

    $script:ItemEditorResult = $null
    $btnOk.Add_Click({
        if ([string]::IsNullOrWhiteSpace($txtName.Text)) { [System.Windows.Forms.MessageBox]::Show("Please enter a friendly name.","Missing info","OK","Warning")|Out-Null; return }
        $typeCode = switch ($cmbType.SelectedItem) { "Windows Service"{"Service"} "Process"{"Process"} "TCP Port"{"Port"} "Ping"{"Ping"} "Disk Space"{"Disk"} "HTTP(S) URL"{"Url"} "TLS Certificate"{"Cert"} "VM Service (Hyper-V)"{"VMService"} "VM Process (Hyper-V)"{"VMProcess"} "VM State (Hyper-V)"{"VMState"} "Backup Drive Rotation"{"BackupDrive"} }
        $target = switch ($typeCode) { "Service"{$txtSvc.Text.Trim()} "Process"{$txtPn.Text.Trim()} "Port"{$txtH.Text.Trim()} "Ping"{$txtPi.Text.Trim()} "Disk"{$txtDs.Text.Trim()} "Url"{$txtU.Text.Trim()} "Cert"{$txtCu.Text.Trim()} "VMService"{$txtVMt.Text.Trim()} "VMProcess"{$txtVMt.Text.Trim()} "VMState"{$txtVSn.Text.Trim()} "BackupDrive"{$txtBd.Text.Trim()} }
        if ([string]::IsNullOrWhiteSpace($target)) { [System.Windows.Forms.MessageBox]::Show("Please fill in the target.","Missing info","OK","Warning")|Out-Null; return }
        $isVM = ($typeCode -eq "VMService" -or $typeCode -eq "VMProcess")
        if ($isVM -and ([string]::IsNullOrWhiteSpace($txtVMn.Text) -or [string]::IsNullOrWhiteSpace($txtVMu.Text))) {
            [System.Windows.Forms.MessageBox]::Show("VM monitors need the VM name and a guest username.","Missing info","OK","Warning")|Out-Null; return
        }
        if ($typeCode -eq "BackupDrive" -and [int]$numBdAlert.Value -lt [int]$numBdWarn.Value) {
            [System.Windows.Forms.MessageBox]::Show("'Seriously overdue after' should be the same as or later than 'Expected rotation every'.","Check the numbers","OK","Warning")|Out-Null; return
        }
        if ($typeCode -eq "Disk" -and [int]$numDc.Value -gt [int]$numDw.Value) {
            [System.Windows.Forms.MessageBox]::Show("The critical level must be lower than the warning level.","Check the numbers","OK","Warning")|Out-Null; return
        }
        if ($chkAuto.Checked -and $typeCode -eq "Process" -and [string]::IsNullOrWhiteSpace($txtExe.Text)) {
            [System.Windows.Forms.MessageBox]::Show("Auto-restart needs the exe path of the program to start.","Missing info","OK","Warning")|Out-Null; return
        }
        $portVal = if ($typeCode -eq "Cert") { [int]$numCp.Value } else { [int]$numP.Value }

        # Guest password: keep existing when the field still shows the placeholder
        $encVMpw = if ($isEdit) { $Existing.EncryptedVMPassword } else { "" }
        if ($isVM -and $txtVMp.Tag -ne "unchanged") { $encVMpw = Protect-PlainPassword $txtVMp.Text }

        # Run-as-user password (Process type only): same keep-existing-if-unchanged pattern
        $encRunAsPw = if ($isEdit) { $Existing.EncryptedRunAsPassword } else { "" }
        if ($typeCode -eq "Process" -and $txtRunAsPass.Tag -ne "unchanged") { $encRunAsPw = Protect-PlainPassword $txtRunAsPass.Text }
        if ($typeCode -eq "Process" -and -not [string]::IsNullOrWhiteSpace($txtRunAsUser.Text) -and [string]::IsNullOrWhiteSpace($txtRunAsPass.Text) -and $txtRunAsPass.Tag -ne "unchanged") {
            [System.Windows.Forms.MessageBox]::Show("You entered a 'Run as user' but no password. Enter the password too, or clear the username to run as whatever account Watchdog itself uses.","Missing info","OK","Warning")|Out-Null; return
        }

        # For VM types, ExePath/Arguments come from the guest fields
        $exePathVal = if ($typeCode -eq "VMProcess") { $txtVMe.Text.Trim() } else { $txtExe.Text.Trim() }
        $argsVal    = if ($typeCode -eq "VMProcess") { $txtVMa.Text.Trim() } else { $txtArgs.Text.Trim() }

        $script:ItemEditorResult = Normalize-Item ([PSCustomObject]@{
            Id=$(if($isEdit){$Existing.Id}else{[guid]::NewGuid().ToString()})
            Name=$txtName.Text.Trim(); Type=$typeCode; Target=$target
            ExePath=$exePathVal; Arguments=$argsVal; WorkingDirectory=$txtWd.Text.Trim()
            HostName=$txtH.Text.Trim(); Port=$portVal
            Url=$txtU.Text.Trim(); ExpectedStatusCode=[int]$numEc.Value; TimeoutSeconds=[int]$numTo.Value
            UrlContains=$txtUc.Text.Trim(); IgnoreCertErrors=$chkUi.Checked; WarnResponseMs=[int]$numSl.Value; DiskWarnPct=[int]$numDw.Value; DiskCritPct=[int]$numDc.Value
            CertWarnDays=[int]$numCw.Value; CheckIntervalSec=[int]$numInterval.Value
            Enabled=$chkEnabled.Checked; AutoRestart=$chkAuto.Checked; RestartAttempts=[int]$numRa.Value
            FailuresBeforeEmail=[int]$numFt.Value; RenotifyMinutes=[int]$numRn.Value; SendRecoveryEmail=$chkRec.Checked
            VMName=$txtVMn.Text.Trim(); VMUsername=$txtVMu.Text.Trim(); EncryptedVMPassword=$encVMpw
            RunAsUser=$(if($typeCode -eq "Process"){$txtRunAsUser.Text.Trim()}else{""}); EncryptedRunAsPassword=$(if($typeCode -eq "Process"){$encRunAsPw}else{""})
            WarnAfterDays=[int]$numBdWarn.Value; AlertAfterDays=[int]$numBdAlert.Value
        })
        $dlg.DialogResult=[System.Windows.Forms.DialogResult]::OK; $dlg.Close()
    })

    $dlg.ShowDialog() | Out-Null
    $dlg.Dispose()     # a closed dialog keeps its window handles until told otherwise
    return $script:ItemEditorResult
}

# ==================================================================
#  Monitoring engine
# ==================================================================
function Show-Balloon { param([string]$Title,[string]$Text,[string]$IconType="Info")
    if (-not $script:General.ShowBalloonTips) { return }
    if (-not $script:UI.Tray) { return }
    try {
        $t = switch ($IconType) { "Error"{[System.Windows.Forms.ToolTipIcon]::Error} "Warning"{[System.Windows.Forms.ToolTipIcon]::Warning} default{[System.Windows.Forms.ToolTipIcon]::Info} }
        $script:UI.Tray.ShowBalloonTip(7000, $Title, $Text, $t)
    } catch { }
}

# Runs one check for an item and returns the raw result. Shared by the monitoring loop
# and the item editor's "Test this check" button, so the two can never disagree about
# what a given item actually does. -State is only needed by BackupDrive, which compares
# against the previous check; pass a fresh blank state for a one-off test.
function Invoke-SingleCheck { param($Item, $State)
    switch ($Item.Type) {
        "Service"     { Test-ServiceUp  -Target $Item.Target }
        "Process"     { Test-ProcessUp  -Target $Item.Target }
        "Port"        { Test-PortUp     -HostName $Item.HostName -Port $Item.Port }
        "Ping"        { Test-PingUp     -Target $Item.Target }
        "Disk"        { Test-DiskSpace  -Target $Item.Target -WarnPct $Item.DiskWarnPct -CritPct $Item.DiskCritPct }
        "Url"         { Test-UrlUp      -Url $Item.Url -ExpectedCode $Item.ExpectedStatusCode -TimeoutSec $Item.TimeoutSeconds -Contains $Item.UrlContains -IgnoreCert $Item.IgnoreCertErrors }
        "Cert"        { Test-CertExpiry -Target $Item.Target -Port $Item.Port -WarnDays $Item.CertWarnDays }
        "VMService"   { Test-VMService  -VMName $Item.VMName -Cred (Get-ItemVMCredential -Item $Item) -ServiceName $Item.Target }
        "VMProcess"   { Test-VMProcess  -VMName $Item.VMName -Cred (Get-ItemVMCredential -Item $Item) -ProcName $Item.Target }
        "VMState"     { Test-VMState -VMName $Item.Target }
        "BackupDrive" { Test-BackupDriveRotation -DriveLetter $Item.Target -WarnAfterDays $Item.WarnAfterDays -AlertAfterDays $Item.AlertAfterDays -LastRotationTime $State.LastRotationTime -WasPresent $State.DriveWasPresent -LastSerial $State.LastDriveSerial -LastSeen $State.DriveLastSeen }
        default       { @{ Status='Down'; Detail='Unknown type' } }
    }
}

# Why alerts and auto-restarts are being held back right now, or "" if they aren't.
function Test-InMaintenance { return [bool]($script:MaintenanceUntil -and (Get-Date) -lt $script:MaintenanceUntil) }
function Get-HoldReason { param($St)
    if (Test-InMaintenance) { return "maintenance mode" }
    if ($St.SnoozeUntil -and (Get-Date) -lt $St.SnoozeUntil) { return "snoozed" }
    if (Test-InStartupGracePeriod) { return "startup grace period" }
    return ""
}

function Set-Maintenance { param([int]$Minutes, [string]$By)
    if ($Minutes -gt 0) {
        $script:MaintenanceUntil = (Get-Date).AddMinutes($Minutes); $script:MaintenanceBy = $By
        Write-Log "Maintenance mode on until $($script:MaintenanceUntil.ToString('yyyy-MM-dd HH:mm')) (by $By). Checks continue; alerts and auto-restarts are held."
    } else {
        if (Test-InMaintenance) { Write-Log "Maintenance mode off (by $By)." }
        $script:MaintenanceUntil = $null; $script:MaintenanceBy = ""
    }
    $script:StateDirty = $true; $script:UiDirty = $true
}

# Items that check rarely (a certificate, once a day) are looked at again sooner while
# they are down, so a recovery is noticed in minutes rather than tomorrow.
function Get-NextDelaySec { param($Item, $St)
    $sec = [Math]::Max(5, [int]$Item.CheckIntervalSec)
    if ($St.LastStatus -eq 'Down' -and $sec -gt 300 -and "$($St.LastMessage)" -notlike "EXPIRED*") { $sec = 300 }
    return $sec
}

# Applies one finished check: updates state and history, and decides about restarts,
# alerts and recovery emails.
function Complete-ItemCheck { param($Item, $Result, [int]$Ms)
    Ensure-ItemState -Item $Item
    $st = $script:ItemState[$Item.Id]
    $prev = $st.LastStatus; $r = $Result
    $detail = ("$($r.Detail)" -replace '[\r\n]+', ' ').Trim()
    $status = "$($r.Status)"

    # Reachable but slow is worth knowing about before it becomes an outage.
    if ($status -eq 'Up' -and [int]$Item.WarnResponseMs -gt 0 -and $Item.Type -in @('Url','Port','Ping')) {
        $took = if ($r.ContainsKey('Ms')) { [int]$r.Ms } else { $Ms }
        if ($took -gt [int]$Item.WarnResponseMs) { $status = 'Warning'; $detail = "Slow: $took ms (limit $($Item.WarnResponseMs) ms) - $detail" }
    }

    $st.LastChecked = Get-Date
    $st.LastMessage = $detail
    $st.LastResponseMs = if ($r.ContainsKey('Ms')) { [int]$r.Ms } else { $Ms }
    $st.Samples.Add([int]$st.LastResponseMs); if ($st.Samples.Count -gt 60) { $st.Samples.RemoveAt(0) }
    $st.TotalChecks++
    if ($status -ne 'Down') { $st.TotalAvailable++ }
    Add-HistorySample -Item $Item -Available ($status -ne 'Down')
    if ($r.ContainsKey('DaysLeft')) { $st.CertDaysLeft = $r.DaysLeft }
    if ($r.ContainsKey('NewLastRotationTime')) {
        $st.LastRotationTime = $r.NewLastRotationTime; $st.DriveWasPresent = $r.NewWasPresent; $st.LastDriveSerial = $r.NewSerial; $st.DriveLastSeen = $r.NewLastSeen
    }

    switch ($status) {
        "Up"      { Complete-UpResult      -Item $Item -St $st -Prev $prev -Detail $detail }
        "Warning" { Complete-WarningResult -Item $Item -St $st -Prev $prev -Detail $detail }
        default   { Complete-DownResult    -Item $Item -St $st -Prev $prev -Detail $detail }
    }
    $st.NextCheckTime = (Get-Date).AddSeconds((Get-NextDelaySec -Item $Item -St $st))
    $script:StateDirty = $true; $script:UiDirty = $true
}

function Complete-UpResult { param($Item, $St, $Prev, [string]$Detail)
    if ($Prev -eq "Down" -or $Prev -eq "Warning") {
        Write-Log "$($Item.Name): RECOVERED - $Detail"
        Show-Balloon -Title "Back online" -Text "$($Item.Name) has recovered." -IconType "Info"
        # If its alert is still waiting in an unsent group, nobody has been told yet - drop
        # it instead of emailing about something that is already fixed.
        foreach ($b in @($script:AlertBatch)) { if ($b.ItemId -eq $Item.Id) { [void]$script:AlertBatch.Remove($b) } }
        # Tell people if (a) an alert went out, or is on its way out right now, or (b) an
        # auto-restart fixed it before the alert threshold was reached.
        $told = $St.EmailSentForIncident -or (Test-SendPending -ItemId $Item.Id)
        if (($told -or $St.RestartAttemptsMade -gt 0) -and $Item.SendRecoveryEmail) {
            $word = switch ($Item.Type) { "Cert" { "RENEWED" } "BackupDrive" { "ROTATED" } default { "UP" } }
            if ($Item.Type -eq "Cert" -and $Prev -eq "Down" -and "$($St.DownDetail)" -notlike "EXPIRED*") { $word = "UP" }   # it was unreachable, not renewed
            $d = [ordered]@{ "Type" = (Get-TypeLabel $Item.Type); "Target" = (Get-TargetLabel $Item) }
            if ($St.DownSince) { $d["Was down for"] = Format-FriendlyDuration ((Get-Date) - $St.DownSince) }
            if ($Prev -eq "Warning" -and $d.Contains("Was down for")) { $v = $d["Was down for"]; $d.Remove("Was down for"); $d["Needed attention for"] = $v }
            $d["Recovered at"] = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); $d["Detail"] = $Detail
            $note = if (-not $told) { "Auto-restarted and recovered before reaching the alert threshold - you weren't separately notified it went down." } else { "" }
            Send-AlertEmail -Status $word -ItemName $Item.Name -Details $d -Note $note -ItemId $Item.Id -Kind 'Up'
        }
    }
    Close-Incident $Item.Id
    $St.ConsecutiveFailures=0; $St.ConsecutiveWarnings=0; $St.RestartAttemptsMade=0; $St.EmailSentForIncident=$false; $St.LastEmailSentTime=$null
    $St.LastSendAttemptTime=$null; $St.DownSince=$null; $St.DownDetail=""; $St.HoldLogged=""; $St.LastStatus="Up"
}

# Shared by Warning and Down: is an email due now? Keeps trying until the FIRST one really
# gets out, then follows the re-notify setting. Never queues a second email while one for
# the same item is still being sent - a slow mail server used to cause duplicates.
function Test-AlertDue { param($Item, $St, [string]$Word)
    if (Test-SendPending -ItemId $Item.Id) { return $false }
    if (-not $St.EmailSentForIncident) {
        if ($St.LastSendAttemptTime -and ((Get-Date) - $St.LastSendAttemptTime).TotalSeconds -lt 60) { return $false }
    } else {
        if ([int]$Item.RenotifyMinutes -le 0) { return $false }
        if ($St.LastEmailSentTime -and ((Get-Date) - $St.LastEmailSentTime).TotalMinutes -lt [int]$Item.RenotifyMinutes) { return $false }
    }
    $hold = Get-HoldReason $St
    if ($hold) {
        if ($St.HoldLogged -ne $hold) { Write-Log "$($Item.Name): $Word during $hold - holding off on the alert."; $St.HoldLogged = $hold }
        return $false
    }
    return $true
}

function Complete-WarningResult { param($Item, $St, $Prev, [string]$Detail)
    # Down -> Warning means the outage itself is over; let the warning email say so.
    if ($Prev -eq "Down") { $St.EmailSentForIncident = $false; $St.LastSendAttemptTime = $null; $St.HoldLogged = ""; Close-Incident $Item.Id }
    $St.LastStatus = "Warning"; $St.ConsecutiveFailures = 0; $St.RestartAttemptsMade = 0; $St.ConsecutiveWarnings++
    if ($Prev -ne "Warning") {
        Write-Log "$($Item.Name): WARNING - $Detail"
        Show-Balloon -Title "Warning" -Text "$($Item.Name): $Detail" -IconType "Warning"
        $St.DownSince = Get-Date
    }
    # Certificates and backup rotation are certain on the first look. Speed and disk space
    # move around, so those wait for the same number of checks as an outage would.
    $need = if ($Item.Type -in @('Cert','BackupDrive')) { 1 } else { [int]$Item.FailuresBeforeEmail }
    if ($St.ConsecutiveWarnings -lt $need -or -not (Test-AlertDue -Item $Item -St $St -Word "WARNING")) { return }
    $St.LastSendAttemptTime = Get-Date
    $word = switch ($Item.Type) { "BackupDrive" { "OVERDUE" } "Cert" { "EXPIRING" } "Disk" { "LOW SPACE" } default { "SLOW" } }
    $note = switch ($Item.Type) { "BackupDrive" { "Rotate the drive as soon as convenient." } "Cert" { "Renew before it expires to avoid an outage." } "Disk" { "Free up some space before it fills." } default { "" } }
    Send-ItemAlert -Item $Item -Word $word -Detail $Detail -Kind 'Warning' -Details ([ordered]@{ "Target" = (Get-TargetLabel $Item); "Detail" = $Detail }) -Note $note
}

function Complete-DownResult { param($Item, $St, $Prev, [string]$Detail)
    # Warning -> Down is worse news than the warning already emailed ("expiring" became
    # "expired"), so it gets its own email instead of being treated as already reported.
    if ($Prev -eq "Warning") { $St.EmailSentForIncident = $false; $St.LastSendAttemptTime = $null; $St.HoldLogged = "" }
    $St.ConsecutiveFailures++; $St.ConsecutiveWarnings = 0; $St.LastStatus = "Down"
    if ($Prev -ne "Down") { Show-Balloon -Title "Down" -Text "$($Item.Name): $Detail" -IconType "Error" }
    if ($Prev -eq "Warning" -or -not $St.DownSince) { $St.DownSince = Get-Date }
    Open-Incident -Item $Item -Detail $Detail

    # A service that is down all weekend checked every 30 seconds used to write about 5,000
    # identical log lines. Log the start, the alert threshold, any change, then half-hourly.
    if ($St.ConsecutiveFailures -eq 1 -or $St.ConsecutiveFailures -eq [int]$Item.FailuresBeforeEmail -or $St.DownDetail -ne $Detail -or
        -not $St.LastDownLogged -or ((Get-Date) - $St.LastDownLogged).TotalMinutes -ge 30) {
        Write-Log "$($Item.Name): DOWN (failure #$($St.ConsecutiveFailures)) - $Detail"
        $St.LastDownLogged = Get-Date
    }
    $St.DownDetail = $Detail

    if ($Item.AutoRestart -and $St.RestartAttemptsMade -lt [int]$Item.RestartAttempts -and -not (Get-HoldReason $St) -and -not (Test-JobRunning -ItemId $Item.Id -KindLike 'restart*')) {
        $St.RestartAttemptsMade++
        Write-Log "$($Item.Name): trying a restart ($($St.RestartAttemptsMade) of $($Item.RestartAttempts))"
        Start-PoolJob -Kind 'restart' -Item $Item
    }

    if ($St.ConsecutiveFailures -lt [int]$Item.FailuresBeforeEmail -or -not (Test-AlertDue -Item $Item -St $St -Word "DOWN")) { return }
    $St.LastSendAttemptTime = Get-Date
    $word = if ($Item.Type -eq "Cert" -and $Detail -like "EXPIRED*") { "EXPIRED" } elseif ($Item.Type -in @("BackupDrive","Disk")) { "CRITICAL" } else { "DOWN" }
    $d = [ordered]@{ "Type" = (Get-TypeLabel $Item.Type); "Target" = (Get-TargetLabel $Item); "Failed checks in a row" = $St.ConsecutiveFailures; "Down since" = $St.DownSince.ToString("yyyy-MM-dd HH:mm:ss"); "Detail" = $Detail }
    $pct = Get-HistoryPercent -Id $Item.Id -Days 30
    if ($null -ne $pct) { $d["Uptime, last 30 days"] = "$pct%" }
    $note = if ($Item.AutoRestart) { "Auto-restart attempts so far: $($St.RestartAttemptsMade) of $($Item.RestartAttempts)." } else { "" }
    Send-ItemAlert -Item $Item -Word $word -Detail $Detail -Kind 'Down' -Details $d -Note $note
}

# Sends straight away, or adds to the group if grouping is switched on.
function Send-ItemAlert { param($Item, [string]$Word, [string]$Detail, [string]$Kind, $Details, [string]$Note)
    if ([int]$script:General.AlertBatchWindowSec -gt 0) {
        Add-ToAlertBatch -ItemId $Item.Id -ItemName $Item.Name -TypeLabel (Get-TypeLabel $Item.Type) -Target (Get-TargetLabel $Item) -StatusWord $Word -Detail $Detail -Kind $Kind
    } else {
        Send-AlertEmail -Status $Word -ItemName $Item.Name -Details $Details -Note $Note -ItemId $Item.Id -Kind $Kind
    }
}

# ==================================================================
#  Parallel checks
#  ---------------------------------------------------------------
#  Checks used to run one after another on the main thread, so one website that took 10
#  seconds to time out froze the window and delayed every other check. Anything that can
#  wait on a network, a VM or a slow API now runs in a small background pool; the main
#  thread only collects finished results. Service and process checks take about a
#  millisecond, so they still run directly.
# ==================================================================
$script:CheckPool = $null
$script:PoolJobs  = New-Object System.Collections.ArrayList
$script:StuckJobs = New-Object System.Collections.ArrayList
$script:PoolFunctions = @('Test-ServiceUp','Test-ProcessUp','Test-PortUp','Test-PingUp','Test-DiskSpace','Test-UrlUp','Resolve-HostPort','Test-CertExpiry','Test-BackupDriveRotation',
    'Unprotect-ToPlainPassword','Get-ItemVMCredential','Test-VMService','Test-VMProcess','Test-VMState','Invoke-SingleCheck','Invoke-RestartAction')

function Get-CheckPool {
    if ($script:CheckPool) { return $script:CheckPool }
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($n in $script:PoolFunctions) {
        $def = (Get-Item -LiteralPath "function:$n").Definition
        $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($n, $def)))
    }
    $script:CheckPool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 8, $iss, $Host)
    $script:CheckPool.Open()
    return $script:CheckPool
}

function Get-JobTimeoutSec { param($Item, [string]$Kind)
    if ($Kind -like 'restart*') { return 120 }
    switch ($Item.Type) {
        'Url'       { return ([int]$Item.TimeoutSeconds + 20) }
        'VMService' { return 90 }
        'VMProcess' { return 90 }
        default     { return 45 }
    }
}

# Kind: 'check' (scheduled), 'test' (one-off, result goes back to a web request),
# 'restart' (automatic) or 'restart-manual' (someone clicked it).
function Start-PoolJob { param([string]$Kind, $Item, $Cmd = $null)
    $state = @{ LastRotationTime=$null; DriveWasPresent=$null; LastDriveSerial=""; DriveLastSeen=$null }
    if ($Kind -eq 'check') { $s = $script:ItemState[$Item.Id]; foreach ($k in @($state.Keys)) { $state[$k] = $s[$k] } }
    $box = [hashtable]::Synchronized(@{ Started = $null })
    $ps = [PowerShell]::Create()
    $ps.RunspacePool = Get-CheckPool
    [void]$ps.AddScript({
        param($Kind, $Item, $State, $Box)
        $Box.Started = Get-Date
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            if ($Kind -like 'restart*') { $out = Invoke-RestartAction -Item $Item -Manual:($Kind -eq 'restart-manual') }
            else { $out = Invoke-SingleCheck -Item $Item -State $State }
            $r = $null; foreach ($x in @($out)) { if ($x -is [hashtable]) { $r = $x } }
            if (-not $r) { throw "The check returned no result" }
        } catch { $r = @{ Status='Down'; Ok=$false; Detail="$($_.Exception.Message)" } }
        $sw.Stop()
        @{ Result = $r; Ms = [int]$sw.ElapsedMilliseconds }
    }).AddArgument($Kind).AddArgument($Item).AddArgument($state).AddArgument($box)
    [void]$script:PoolJobs.Add(@{ PS=$ps; Handle=$ps.BeginInvoke(); Kind=$Kind; Item=$Item; Cmd=$Cmd; Box=$box; TimeoutSec=(Get-JobTimeoutSec -Item $Item -Kind $Kind) })
}

function Test-JobRunning { param([string]$ItemId, [string]$KindLike)
    foreach ($j in $script:PoolJobs) { if ($j.Item.Id -eq $ItemId -and $j.Kind -like $KindLike) { return $true } }
    return $false
}

function Receive-PoolJobs {
    foreach ($z in @($script:StuckJobs)) { if ($z.Handle.IsCompleted) { try { $z.PS.Dispose() } catch { }; $script:StuckJobs.Remove($z) } }
    if ($script:PoolJobs.Count -eq 0) { return }
    foreach ($j in @($script:PoolJobs)) {
        $res = $null
        if ($j.Handle.IsCompleted) {
            try { $res = @($j.PS.EndInvoke($j.Handle))[-1] } catch { $res = $null }
            try { $j.PS.Dispose() } catch { }
            if (-not $res -or -not $res.Result) { $res = @{ Result=@{ Status='Down'; Ok=$false; Detail='The check failed to run' }; Ms=0 } }
        } elseif ($j.Box.Started -and ((Get-Date) - $j.Box.Started).TotalSeconds -gt $j.TimeoutSec) {
            # A hung check must not hold its slot for ever. Ask it to stop, report it, move on.
            try { [void]$j.PS.BeginStop($null, $null) } catch { }
            [void]$script:StuckJobs.Add($j)
            $res = @{ Result=@{ Status='Down'; Ok=$false; Detail="Timed out after $($j.TimeoutSec) seconds" }; Ms=($j.TimeoutSec * 1000) }
            if ($script:StuckJobs.Count -ge 4) { $script:CheckPool = $null }   # next job gets a fresh pool
        } else { continue }
        $script:PoolJobs.Remove($j)

        try { Complete-PoolJob -Job $j -Result $res.Result -Ms $res.Ms }
        catch { Write-Log "Check error on $($j.Item.Name): $($_.Exception.Message)" }
    }
}

function Complete-PoolJob { param($Job, $Result, [int]$Ms)
    $item = $Job.Item
    if ($Job.Kind -eq 'test') { Complete-WebCommand -Cmd $Job.Cmd -Result @{ ok=$true; status="$($Result.Status)"; detail="$($Result.Detail)"; ms=$Ms }; return }

    if ($Job.Kind -like 'restart*') {
        $tag = if ($Result.Ok) { "issued" } else { "FAILED" }
        $what = if ($Job.Kind -eq 'restart-manual') { "manual restart" } else { "restart attempt" }
        Write-Log "$($item.Name): $what $tag - $($Result.Detail)"
        if ($Job.Cmd) { Complete-WebCommand -Cmd $Job.Cmd -Result @{ ok=[bool]$Result.Ok; error="$($Result.Detail)"; detail="$($Result.Detail)" } }
        # Look again shortly rather than waiting a whole interval to see if it worked.
        if ($script:ItemState.ContainsKey($item.Id)) {
            $soon = (Get-Date).AddSeconds(10); $st = $script:ItemState[$item.Id]
            if ($st.NextCheckTime -gt $soon) { $st.NextCheckTime = $soon }
        }
        return
    }

    # The item may have been edited, disabled or removed while its check was running. A
    # result for the old settings would be misleading, so drop it and check again.
    $current = Get-ItemById $item.Id
    if (-not $current -or -not $current.Enabled) { return }
    if (-not [object]::ReferenceEquals($current, $item)) { return }
    Complete-ItemCheck -Item $item -Result $Result -Ms $Ms
}

function Start-DueChecks {
    $now = Get-Date
    foreach ($it in @($script:Items)) {
        Ensure-ItemState -Item $it     # before the enabled test: a disabled item still needs somewhere to record that
        $st = $script:ItemState[$it.Id]
        if (-not $it.Enabled) {
            if ($st.LastStatus -ne "Disabled") { $st.LastStatus = "Disabled"; $st.DownSince = $null; $st.EmailSentForIncident = $false; $st.ConsecutiveFailures = 0; Close-Incident $it.Id; $script:StateDirty = $true; $script:UiDirty = $true }
            continue
        }
        if ($null -ne $st.NextCheckTime -and $now -lt $st.NextCheckTime) { continue }
        if (Test-JobRunning -ItemId $it.Id -KindLike 'check') { continue }
        if ($it.Type -eq 'Service' -or $it.Type -eq 'Process') {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-SingleCheck -Item $it -State $st
                Complete-ItemCheck -Item $it -Result $r -Ms ([int]$sw.ElapsedMilliseconds)
            } catch {
                Write-Log "Check error on $($it.Name): $($_.Exception.Message)"
                $st.NextCheckTime = (Get-Date).AddSeconds([Math]::Max(5,[int]$it.CheckIntervalSec))
            }
        } else { Start-PoolJob -Kind 'check' -Item $it }
    }
}

# ==================================================================
#  Web UI - server side
#  ---------------------------------------------------------------
#  Built on Windows' own HTTP stack (http.sys), so there is nothing extra to install.
#   * HTTPS only, with a self-signed certificate unless you supply your own.
#   * Sign-in is Windows sign-in. Local administrators have full control; you can add one
#     more group with full control and one that can only look.
#   * Until "allow other computers" is ticked, only this machine is answered.
#  Page requests are served by small worker runspaces. They never touch monitoring state:
#  they hand each action to the main thread through a queue and wait for its answer.
# ==================================================================
$script:Web = [hashtable]::Synchronized(@{
    Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    Wake  = New-Object System.Threading.AutoResetEvent($false)
    Snapshot = '{}'; Version = (Get-Random -Maximum 1000000) * 1000; LastSeen = [datetime]::MinValue
    Running = $false; Listener = $null; AdminSids = @(); ViewerSids = @(); AllowRemote = $false
    LogPath = $script:LogPath; Html = ''; Csp = ''
})
$script:WebStatus = "Not running"; $script:WebPool = $null; $script:WebWorkers = @()
$script:SnapshotDirty = $true; $script:WebRestartAt = [datetime]::MinValue; $script:WebActiveKey = ""; $script:LastSnapshotAt = [datetime]::MinValue
$script:WebAppId = "{7b1f7a52-6d0c-4c55-9d0e-3a0f5c1d9843}"
$script:WebRuleName = "Watchdog Web UI"
$script:WebCertName = "Watchdog web UI"

function Set-WebStatus { param([string]$Text)
    if ($script:WebStatus -ne $Text) { $script:WebStatus = $Text; Write-Log "Web UI: $Text"; $script:StateDirty = $true; $script:UiDirty = $true }
}

function Get-WebKey { $g = $script:General; return "$($g.WebEnabled)|$($g.WebAllowRemote)|$($g.WebPort)|$($g.WebAdminGroup)|$($g.WebViewerGroup)|$($g.WebCertThumbprint)" }
function Request-WebRestart { $script:WebActiveKey = ""; $script:WebRestartAt = (Get-Date).AddSeconds(1) }
function Request-WebRestartIfChanged { if ((Get-WebKey) -ne $script:WebActiveKey) { Request-WebRestart } }

function Get-WebUrl {
    $h = if ($script:General.WebAllowRemote) { $env:COMPUTERNAME.ToLower() } else { "localhost" }
    return "https://${h}:$([int]$script:General.WebPort)/"
}

# Turns "DOMAIN\Group", "Group" or a SID into a SID string. Throws if Windows doesn't know it.
function Resolve-AccountSid { param([string]$Name)
    $n = $Name.Trim()
    if ($n -match '^S-1-[\d-]+$') { return $n }
    return (New-Object System.Security.Principal.NTAccount($n)).Translate([System.Security.Principal.SecurityIdentifier]).Value
}

function Invoke-Netsh { param([string[]]$Arguments)
    $out = & "$env:SystemRoot\System32\netsh.exe" @Arguments 2>&1 | Out-String
    return @{ Ok = ($LASTEXITCODE -eq 0); Text = $out.Trim() }
}

function Get-WebCertificate {
    $want = "$($script:General.WebCertThumbprint)" -replace '[^0-9A-Fa-f]', ''
    if ($want) {
        $c = Get-Item -LiteralPath "Cert:\LocalMachine\My\$want" -ErrorAction SilentlyContinue
        if (-not $c) { throw "certificate $want is not in the computer's Personal store" }
        if (-not $c.HasPrivateKey) { throw "certificate $want has no private key on this computer" }
        if ($c.NotAfter -lt (Get-Date)) { throw "certificate $want expired on $($c.NotAfter.ToString('yyyy-MM-dd'))" }
        return $c
    }
    $c = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq $script:WebCertName -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date).AddDays(30) } | Sort-Object NotAfter -Descending | Select-Object -First 1
    if ($c) { return $c }
    $names = @($env:COMPUTERNAME.ToLower())
    try { $fqdn = [System.Net.Dns]::GetHostEntry('').HostName.ToLower(); if ($fqdn -and $fqdn -notin $names) { $names += $fqdn } } catch { }
    $names += "localhost"
    try { $c = New-SelfSignedCertificate -DnsName $names -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddYears(5) -ErrorAction Stop }
    catch { $c = New-SelfSignedCertificate -DnsName $names -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop }   # older Windows has no -NotAfter
    $c.FriendlyName = $script:WebCertName
    Write-Log "Web UI: created a self-signed certificate for $($names -join ', ')."
    return $c
}

# Ties the certificate to the port, for IPv4 and IPv6 ("localhost" is often IPv6). Refuses
# to touch a port that already has some other program's certificate on it.
function Set-WebCertBinding { param([int]$Port, [string]$Thumbprint)
    foreach ($addr in @("0.0.0.0:$Port", "[::]:$Port")) {
        $cur = (Invoke-Netsh @('http','show','sslcert',"ipport=$addr")).Text
        $bound = $cur -match '\b[0-9a-fA-F]{40}\b'
        $ours  = $cur -match [regex]::Escape($script:WebAppId)
        if ($bound -and -not $ours) { throw "port $Port is already used for HTTPS by another program - choose a different port" }
        if ($bound -and $cur -match $Thumbprint) { continue }
        if ($bound) { [void](Invoke-Netsh @('http','delete','sslcert',"ipport=$addr")) }
        $r = Invoke-Netsh @('http','add','sslcert',"ipport=$addr","certhash=$Thumbprint","appid=$($script:WebAppId)","certstorename=MY")
        if (-not $r.Ok) { throw "could not attach the certificate to port ${Port}: $($r.Text)" }
    }
}

function Set-WebFirewall { param([bool]$Open, [int]$Port)
    try {
        $rule = Get-NetFirewallRule -DisplayName $script:WebRuleName -ErrorAction SilentlyContinue
        if ($rule) {
            $same = $Open -and @($rule).Count -eq 1 -and "$(($rule | Get-NetFirewallPortFilter).LocalPort)" -eq "$Port"
            if ($same) { return }
            $rule | Remove-NetFirewallRule -ErrorAction Stop
        }
        if ($Open) { New-NetFirewallRule -DisplayName $script:WebRuleName -Description "Lets other computers open the Watchdog web page" -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Domain,Private -ErrorAction Stop | Out-Null }
    } catch { Write-Log "WARNING: Web UI firewall rule could not be updated: $($_.Exception.Message)" }
}

function Start-WebServer {
    $g = $script:General; $port = [int]$g.WebPort
    $script:WebActiveKey = Get-WebKey
    if (-not $g.WebEnabled) { if (Test-IsElevated) { Set-WebFirewall -Open $false -Port $port }; Set-WebStatus "Switched off"; return }
    if (-not (Test-IsElevated)) { Set-WebStatus "Needs administrator rights to start"; return }
    try {
        $admins = @('S-1-5-32-544'); $viewers = @()     # local Administrators always keep access
        foreach ($n in @("$($g.WebAdminGroup)" -split ';' | Where-Object { $_.Trim() }))  { try { $admins  += Resolve-AccountSid $n } catch { Write-Log "WARNING: Web UI: Windows does not recognise '$($n.Trim())' (full control)." } }
        foreach ($n in @("$($g.WebViewerGroup)" -split ';' | Where-Object { $_.Trim() })) { try { $viewers += Resolve-AccountSid $n } catch { Write-Log "WARNING: Web UI: Windows does not recognise '$($n.Trim())' (view only)." } }

        $cert = Get-WebCertificate
        Set-WebCertBinding -Port $port -Thumbprint $cert.Thumbprint
        Set-WebFirewall -Open ([bool]$g.WebAllowRemote) -Port $port

        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("https://+:$port/")
        $listener.AuthenticationSchemes = [System.Net.AuthenticationSchemes]::IntegratedWindowsAuthentication
        $listener.IgnoreWriteExceptions = $true
        $listener.Start()
        Start-WebWorkers -Listener $listener -AdminSids $admins -ViewerSids $viewers -AllowRemote ([bool]$g.WebAllowRemote)
        Set-WebStatus "Running at $(Get-WebUrl)"
    } catch {
        Stop-WebServer
        $script:WebRestartAt = (Get-Date).AddMinutes(2); $script:WebActiveKey = ""     # try again: DNS or a domain controller may not be ready at boot
        Set-WebStatus "FAILED to start: $($_.Exception.Message)"
    }
}

function Start-WebWorkers { param($Listener, $AdminSids, $ViewerSids, [bool]$AllowRemote)
    $w = $script:Web
    $w.Listener = $Listener; $w.AdminSids = @($AdminSids); $w.ViewerSids = @($ViewerSids); $w.AllowRemote = $AllowRemote
    $html = $script:WebPage -replace "`r", ""
    # Only the one script that ships in the page may run - the browser refuses anything else.
    $m = [regex]::Match($html, '(?s)<script>(.*?)</script>')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = [Convert]::ToBase64String($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($m.Groups[1].Value)))
    $w.Html = $html
    $w.Csp = "default-src 'none'; script-src 'sha256-$hash'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    $w.Running = $true
    $script:WebPool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 6)
    $script:WebPool.Open()
    $script:WebWorkers = @(foreach ($i in 1..6) {
        $ps = [PowerShell]::Create(); $ps.RunspacePool = $script:WebPool
        [void]$ps.AddScript($script:WebWorkerScript).AddArgument($w)
        @{ PS = $ps; Handle = $ps.BeginInvoke() }
    })
}

function Stop-WebServer {
    $script:Web.Running = $false
    if ($script:Web.Listener) { try { $script:Web.Listener.Abort() } catch { }; $script:Web.Listener = $null }
    foreach ($x in $script:WebWorkers) { try { [void]$x.PS.BeginStop($null, $null) } catch { } }
    $script:WebWorkers = @()
    if ($script:WebPool) { try { [void]$script:WebPool.BeginClose($null, $null) } catch { }; $script:WebPool = $null }
}

# Called every engine step; does nothing unless a (re)start is due.
function Update-WebServer {
    if ($script:WebActiveKey -ne "" -or (Get-Date) -lt $script:WebRestartAt) { return }
    Stop-WebServer
    Start-WebServer
}

# ------------------------------------------------------------------
#  Runs inside each worker. Only $Web is shared; everything else is local.
# ------------------------------------------------------------------
$script:WebWorkerScript = {
    param($Web)
    function Send-Response { param($Ctx, [int]$Code, [string]$Type, [string]$Text)
        $r = $Ctx.Response
        $r.StatusCode = $Code; $r.ContentType = "$Type; charset=utf-8"
        $r.Headers["Cache-Control"] = "no-store"; $r.Headers["X-Content-Type-Options"] = "nosniff"; $r.Headers["X-Frame-Options"] = "DENY"
        $r.Headers["Referrer-Policy"] = "no-referrer"; $r.Headers["Content-Security-Policy"] = $Web.Csp
        $b = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $r.ContentLength64 = $b.Length
        if ($b.Length -gt 0) { $r.OutputStream.Write($b, 0, $b.Length) }
        $r.Close()
    }
    function Send-Json { param($Ctx, [int]$Code, $Data) Send-Response $Ctx $Code "application/json" (ConvertTo-Json -InputObject $Data -Depth 6 -Compress) }

    # 'admin', 'viewer' or ''. On this machine itself Windows hands over a cut-down token where
    # Administrators is marked "deny only" (that is what UAC does), so that form counts too.
    function Get-Role { param($Ctx)
        $id = $null; if ($Ctx.User) { $id = $Ctx.User.Identity }
        if (-not $id -or -not $id.IsAuthenticated) { return '' }
        $sids = @{}
        foreach ($c in $id.Claims) {
            if ($c.Type -like '*/groupsid' -or $c.Type -like '*/primarysid' -or $c.Type -like '*/primarygroupsid') { $sids[$c.Value] = $true }
            elseif ($c.Type -like '*/denyonlysid' -and $c.Value -eq 'S-1-5-32-544') { $sids[$c.Value] = $true }
        }
        foreach ($s in $Web.AdminSids)  { if ($sids.ContainsKey($s)) { return 'admin' } }
        foreach ($s in $Web.ViewerSids) { if ($sids.ContainsKey($s)) { return 'viewer' } }
        return ''
    }

    # Hands an action to the main thread and waits for its answer.
    function Invoke-Main { param([string]$Op, $Body, [string]$User, [int]$WaitSec = 30)
        $cmd = [hashtable]::Synchronized(@{ Op=$Op; Body=$Body; User=$User; Result=$null; Done=(New-Object System.Threading.ManualResetEvent($false)) })
        $Web.Queue.Enqueue($cmd); [void]$Web.Wake.Set()
        if ($cmd.Done.WaitOne($WaitSec * 1000)) { return $cmd.Result }
        return @{ ok=$false; error="Watchdog is busy and did not answer in time. Try again in a moment." }
    }

    # Newest part of the log. Lines are plain .NET strings: text that came from Get-Content
    # carries hidden properties and would reach the browser as objects instead of text.
    function Get-LogTail { param([int]$Max)
        if (-not [System.IO.File]::Exists($Web.LogPath)) { return ,@() }
        $fs = New-Object System.IO.FileStream($Web.LogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $take = [int][Math]::Min($fs.Length, 262144); [void]$fs.Seek(-$take, [System.IO.SeekOrigin]::End)
            $buf = New-Object byte[] $take; $got = 0
            while ($got -lt $take) { $n = $fs.Read($buf, $got, $take - $got); if ($n -le 0) { break }; $got += $n }
            $cut = $take -lt $fs.Length
        } finally { $fs.Dispose() }
        $lines = [System.Text.Encoding]::UTF8.GetString($buf, 0, $got).Split([char]10)
        $out = New-Object 'System.Collections.Generic.List[string]'
        for ($i = $(if ($cut) { 1 } else { 0 }); $i -lt $lines.Length; $i++) { $l = $lines[$i].TrimEnd([char]13); if ($l) { $out.Add($l) } }
        if ($out.Count -gt $Max) { $out.RemoveRange(0, $out.Count - $Max) }
        return ,$out.ToArray()
    }

    function Get-PickList { param([string]$Kind)
        $rows = New-Object System.Collections.ArrayList
        switch ($Kind) {
            'services'  { foreach ($s in (Get-Service | Sort-Object DisplayName)) { [void]$rows.Add(@{ v="$($s.Name)"; t="$($s.DisplayName) ($($s.Status))" }) } }
            'processes' { foreach ($p in (Get-Process | Group-Object Name | Sort-Object Name)) { [void]$rows.Add(@{ v="$($p.Name)"; t="$($p.Count) running" }) } }
            'drives'    { foreach ($d in (Get-CimInstance Win32_LogicalDisk | Sort-Object DeviceID)) { [void]$rows.Add(@{ v="$($d.DeviceID)"; t="$(if ($d.VolumeName) { $d.VolumeName } else { 'no label' })" }) } }
            'vms'       { foreach ($v in (Get-VM -ErrorAction Stop | Sort-Object Name)) { [void]$rows.Add(@{ v="$($v.Name)"; t="$($v.State)" }) } }
        }
        return ,$rows.ToArray()
    }

    function Invoke-Request { param($Ctx)
        $q = $Ctx.Request; $path = $q.Url.AbsolutePath.ToLowerInvariant()
        if (-not $Web.AllowRemote -and -not $q.IsLocal) { Send-Response $Ctx 403 "text/plain" "Watchdog only answers on the server itself. Turn on 'Allow other computers' in its settings to open it from here."; return }
        $role = Get-Role $Ctx
        $user = ''; if ($Ctx.User) { $user = "$($Ctx.User.Identity.Name)" }
        if (-not $role) { Send-Response $Ctx 403 "text/plain" "$user is not allowed to use Watchdog. Sign in with an account in this server's Administrators group, or ask for your group to be added in Watchdog's settings."; return }

        if ($q.HttpMethod -eq 'GET') {
            switch ($path) {
                '/' { Send-Response $Ctx 200 "text/html" $Web.Html; return }
                '/api/state' {
                    $idle = ((Get-Date) - $Web.LastSeen).TotalSeconds; $Web.LastSeen = Get-Date
                    if ($idle -gt 60) { [void](Invoke-Main 'refresh' $null $user 10) }     # nobody was watching, so the stored copy is old
                    if ("$($q.QueryString['v'])" -eq "$($Web.Version)") { Send-Response $Ctx 200 "application/json" '{"same":true}'; return }
                    Send-Response $Ctx 200 "application/json" ('{"user":' + (ConvertTo-Json -InputObject $user) + ',"role":"' + $role + '",' + $Web.Snapshot.Substring(1)); return
                }
                '/api/log' { Send-Json $Ctx 200 @{ lines = [string[]](Get-LogTail 1000) }; return }
            }
            if ($role -eq 'admin') {
                switch ($path) {
                    '/api/config' { Send-Json $Ctx 200 (Invoke-Main 'getconfig' $null $user); return }
                    '/api/export' { Send-Json $Ctx 200 (Invoke-Main 'export' $null $user); return }
                    '/api/pick'   {
                        try { Send-Json $Ctx 200 @{ ok=$true; rows=[object[]](Get-PickList "$($q.QueryString['kind'])") } }
                        catch { Send-Json $Ctx 200 @{ ok=$false; error="$($_.Exception.Message)" } }
                        return
                    }
                }
            }
            Send-Response $Ctx 404 "text/plain" "Not found"; return
        }

        if ($q.HttpMethod -ne 'POST' -or $path -notmatch '^/api/do/([a-z]+)$') { Send-Response $Ctx 404 "text/plain" "Not found"; return }
        $op = $Matches[1]
        # The browser signs in by itself, so another website could try to post here on your
        # behalf. It can't add this header or fake its origin, which is what stops it.
        $origin = "$($q.Headers['Origin'])"
        if ("$($q.Headers['X-Watchdog'])" -ne '1' -or ($origin -and $origin -ne "$($q.Url.Scheme)://$($q.UserHostName)")) { Send-Json $Ctx 403 @{ ok=$false; error="Request blocked" }; return }
        if ($role -ne 'admin') { Send-Json $Ctx 403 @{ ok=$false; error="Your account can view Watchdog but not change it." }; return }
        if ($q.ContentLength64 -lt 0 -or $q.ContentLength64 -gt 2097152) { Send-Json $Ctx 413 @{ ok=$false; error="That request is too large" }; return }
        $sr = New-Object System.IO.StreamReader($q.InputStream, [System.Text.Encoding]::UTF8); $raw = $sr.ReadToEnd(); $sr.Dispose()
        $body = $null
        if ($raw) { try { $body = $raw | ConvertFrom-Json } catch { Send-Json $Ctx 400 @{ ok=$false; error="That request could not be read" }; return } }
        $wait = if ($op -eq 'test' -or $op -eq 'restart') { 130 } else { 30 }
        Send-Json $Ctx 200 (Invoke-Main $op $body $user $wait)
    }

    while ($Web.Running) {
        $ctx = $null
        try { $ctx = $Web.Listener.GetContext() } catch { if ($Web.Running) { Start-Sleep -Milliseconds 200 }; continue }
        try { Invoke-Request $ctx }
        catch { try { Send-Json $ctx 500 @{ ok=$false; error="$($_.Exception.Message)" } } catch { try { $ctx.Response.Abort() } catch { } } }
    }
}

# ------------------------------------------------------------------
#  Main-thread side: the actions behind the buttons
# ------------------------------------------------------------------
function Complete-WebCommand { param($Cmd, $Result)
    if (-not $Cmd) { return }
    $Cmd.Result = $Result; [void]$Cmd.Done.Set()
}

function Invoke-WebCommands {
    $cmd = $null
    while ($script:Web.Queue.TryDequeue([ref]$cmd)) {
        $r = $null
        try { $r = Invoke-WebOperation -Op $cmd.Op -Body $cmd.Body -User $cmd.User -Cmd $cmd }
        catch { Write-Log "Web request '$($cmd.Op)' failed: $($_.Exception.Message)"; $r = @{ ok=$false; error="$($_.Exception.Message)" } }
        if ($null -ne $r) { Complete-WebCommand -Cmd $cmd -Result $r }     # $null = a background job will answer later
    }
}

$script:ItemTypes = @('Service','Process','Port','Ping','Url','Cert','Disk','VMState','VMService','VMProcess','BackupDrive')

# Builds an item from what the page sent. Passwords only travel towards the server: the
# page never receives one, and sending none keeps the stored one.
function ConvertTo-ItemFromWeb { param($In)
    $old = Get-ItemById "$(Get-Prop $In 'Id' '')"
    $src = [ordered]@{}
    foreach ($p in $In.PSObject.Properties) { if ($p.Name -notlike 'Encrypted*') { $src[$p.Name] = $p.Value } }
    $src['Id'] = if ($old) { $old.Id } else { [guid]::NewGuid().ToString() }
    $src['EncryptedVMPassword']    = if ($old) { $old.EncryptedVMPassword } else { '' }
    $src['EncryptedRunAsPassword'] = if ($old) { $old.EncryptedRunAsPassword } else { '' }
    if ("$(Get-Prop $In 'VMPassword' '')")    { $src['EncryptedVMPassword']    = Protect-PlainPassword "$($In.VMPassword)" }
    if ("$(Get-Prop $In 'RunAsPassword' '')") { $src['EncryptedRunAsPassword'] = Protect-PlainPassword "$($In.RunAsPassword)" }
    if (-not "$(Get-Prop $In 'RunAsUser' '')".Trim()) { $src['EncryptedRunAsPassword'] = '' }
    $item = Normalize-Item ([PSCustomObject]$src)
    foreach ($f in @('Name','Target','HostName','Url','VMName','VMUsername','ExePath','Arguments','WorkingDirectory','RunAsUser')) { $item.$f = "$($item.$f)".Trim() }
    if ($item.Type -eq 'Port') { $item.Target = $item.HostName } elseif ($item.Type -eq 'Url') { $item.Target = $item.Url }

    $err = ""
    if ($item.Type -notin $script:ItemTypes) { $err = "Unknown monitor type." }
    elseif (-not $item.Name -or $item.Name -eq 'Unnamed') { $err = "Give it a name." }
    elseif (-not $item.Target) { $err = "Fill in what to watch." }
    elseif ($item.Type -eq 'Url' -and $item.Url -notmatch '^https?://[^/\s]+') { $err = "The URL must start with http:// or https://" }
    elseif ($item.Type -in @('Disk','BackupDrive') -and $item.Target -notmatch '^[A-Za-z]:?\\?$') { $err = "Enter a drive letter, for example D:" }
    elseif ($item.Type -in @('VMService','VMProcess') -and (-not $item.VMName -or -not $item.VMUsername)) { $err = "VM checks need the VM name and a guest username." }
    elseif ($item.Type -in @('VMService','VMProcess') -and -not $item.EncryptedVMPassword) { $err = "Enter the guest password." }
    elseif ($item.Type -eq 'BackupDrive' -and $item.AlertAfterDays -lt $item.WarnAfterDays) { $err = "'Seriously overdue' must be the same as, or later than, 'expected every'." }
    elseif ($item.Type -eq 'Disk' -and $item.DiskCritPct -gt $item.DiskWarnPct) { $err = "The critical level must be lower than the warning level." }
    elseif ($item.RunAsUser -and -not $item.EncryptedRunAsPassword) { $err = "Enter the password for the 'run as' account, or clear the username." }
    elseif ($item.AutoRestart -and $item.Type -in @('Process','VMProcess') -and -not $item.ExePath) { $err = "Auto-restart needs the path of the program to start." }
    return @{ Item=$item; Old=$old; Error=$err }
}

function Get-ConfigForWeb {
    $g = [ordered]@{}; foreach ($k in $script:General.Keys) { if ($k -ne 'LastReportedBootTime') { $g[$k] = $script:General[$k] } }
    $e = [ordered]@{}; foreach ($k in $script:Email.Keys) { if ($k -ne 'EncryptedPassword') { $e[$k] = $script:Email[$k] } }
    $e['HasPassword'] = [bool]$script:Email.EncryptedPassword
    return @{ ok=$true; general=$g; email=$e; webStatus="$($script:WebStatus)"; webUrl=(Get-WebUrl); configDir="$($script:ConfigDir)"; computer="$env:COMPUTERNAME"; bootTask=(Get-BootTaskState) }
}

function Set-SettingsFromWeb { param($Body, [string]$User)
    $gIn = Get-Prop $Body 'general' $null; $eIn = Get-Prop $Body 'email' $null
    $before = Get-WebKey
    if ($gIn) {
        foreach ($k in @('WebAdminGroup','WebViewerGroup')) {
            foreach ($n in @("$(Get-Prop $gIn $k '')" -split ';' | Where-Object { $_.Trim() })) {
                try { [void](Resolve-AccountSid $n) } catch { return @{ ok=$false; error="Windows does not recognise the group or user '$($n.Trim())'. Use DOMAIN\Group." } }
            }
        }
        $ranges = @{ SchedulerResolutionSec=@(5,1,60); HeartbeatHour=@(8,0,23); StartupGraceMinutes=@(10,0,120); AlertBatchWindowSec=@(0,0,600); WebPort=@(9843,1024,65535) }
        foreach ($k in $ranges.Keys) { if ($null -ne (Get-Prop $gIn $k $null)) { $r = $ranges[$k]; $script:General[$k] = ConvertTo-IntInRange $gIn.$k $r[0] $r[1] $r[2] } }
        foreach ($k in @('DailyHeartbeat','ExperimentalFeaturesEnabled','WebEnabled','WebAllowRemote')) { if ($null -ne (Get-Prop $gIn $k $null)) { $script:General[$k] = [bool]$gIn.$k } }
        foreach ($k in @('InstanceName','WebAdminGroup','WebViewerGroup','WebCertThumbprint')) { if ($null -ne (Get-Prop $gIn $k $null)) { $script:General[$k] = "$($gIn.$k)".Trim() } }
        $m = "$(Get-Prop $gIn 'RestartNotifyMode' '')"; if ($m -in @('Off','UnexpectedOnly','All')) { $script:General.RestartNotifyMode = $m }
    }
    if ($eIn) {
        foreach ($k in @('SmtpServer','Username','From','To','SubjectPrefix')) { if ($null -ne (Get-Prop $eIn $k $null)) { $script:Email[$k] = "$($eIn.$k)".Trim() } }
        if ($null -ne (Get-Prop $eIn 'SmtpPort' $null)) { $script:Email.SmtpPort = ConvertTo-IntInRange $eIn.SmtpPort 587 1 65535 }
        if ($null -ne (Get-Prop $eIn 'UseSSL' $null)) { $script:Email.UseSSL = [bool]$eIn.UseSSL }
        if ("$(Get-Prop $eIn 'Password' '')") { $script:Email.EncryptedPassword = Protect-PlainPassword "$($eIn.Password)" }
        if (-not $script:Email.Username) { $script:Email.EncryptedPassword = "" }
    }
    if (-not (Save-AppConfig)) { return @{ ok=$false; error="The settings could not be saved - see the log." } }
    Write-Log "Settings changed from the web page by $User."
    Refresh-SettingsUI
    $moved = (Get-WebKey) -ne $before
    if ($moved) { Request-WebRestart }
    return @{ ok=$true; webChanged=$moved; url=(Get-WebUrl) }
}

function Invoke-WebOperation { param([string]$Op, $Body, [string]$User, $Cmd)
    $ids = @(Get-Prop $Body 'ids' @() | ForEach-Object { "$_" })
    switch ($Op) {
        'refresh'   { Publish-WebSnapshot -Force; return @{ ok=$true } }
        'getconfig' { return (Get-ConfigForWeb) }
        'export'    { Write-Log "Config exported from the web page by $User (passwords stripped)."; return @{ ok=$true; json=(Get-ExportJson) } }
        'import' {
            $doc = "$(Get-Prop $Body 'json' '')" | ConvertFrom-Json
            if (-not $doc -or -not ($doc.PSObject.Properties.Name -contains 'General')) { return @{ ok=$false; error="That is not a Watchdog config file." } }
            Import-ConfigDocument -Doc $doc
            if (-not (Save-AppConfig)) { return @{ ok=$false; error="The imported settings could not be saved - see the log." } }
            Write-Log "Config imported from the web page by $User ($($script:Items.Count) item(s))."
            Refresh-SettingsUI; Request-CheckAll; Publish-WebSnapshot -Force
            return @{ ok=$true; count=$script:Items.Count }
        }
        'settings'  { return (Set-SettingsFromWeb -Body $Body -User $User) }
        'testemail' {
            if (-not $script:Email.SmtpServer -or -not $script:Email.To) { return @{ ok=$false; error="Enter the mail server and at least one recipient, then save." } }
            $script:LastTestEmail = $null
            Send-TestEmail; Write-Log "Test email requested from the web page by $User."
            return @{ ok=$true }
        }
        'testresult' { if ($script:LastTestEmail) { return @{ ok=$true; done=$true; sent=[bool]$script:LastTestEmail.Ok; error="$($script:LastTestEmail.Error)" } }; return @{ ok=$true; done=$false } }
        'save' {
            $x = ConvertTo-ItemFromWeb (Get-Prop $Body 'item' $null)
            if ($x.Error) { return @{ ok=$false; error=$x.Error } }
            if ($x.Old) { Set-ItemInPlace -Old $x.Old -New $x.Item } else { [void]$script:Items.Add($x.Item); Ensure-ItemState -Item $x.Item }
            $script:NextDueScan = [datetime]::MinValue
            if (-not (Save-AppConfig)) { return @{ ok=$false; error="The change could not be saved - see the log." } }
            Write-Log "$(if ($x.Old) { 'Edited' } else { 'Added' }): $($x.Item.Name) (web, $User)"
            Publish-WebSnapshot -Force
            return @{ ok=$true; id=$x.Item.Id }
        }
        'test' {
            $in = Get-Prop $Body 'item' $null
            if ($in -and -not "$(Get-Prop $in 'Name' '')") { $in | Add-Member -NotePropertyName Name -NotePropertyValue 'test' -Force }
            $x = ConvertTo-ItemFromWeb $in
            if ($x.Error -and $x.Error -notlike 'Auto-restart*') { return @{ ok=$false; error=$x.Error } }
            $x.Item.Id = [guid]::NewGuid().ToString()
            Start-PoolJob -Kind 'test' -Item $x.Item -Cmd $Cmd
            return $null
        }
        'delete' {
            $gone = @($script:Items | Where-Object { $_.Id -in $ids })
            if ($gone.Count -eq 0) { return @{ ok=$false; error="Those items no longer exist." } }
            $keep = New-Object System.Collections.ArrayList; foreach ($i in $script:Items) { if ($i.Id -notin $ids) { [void]$keep.Add($i) } }
            $script:Items = $keep; Remove-OrphanState
            if (-not (Save-AppConfig)) { return @{ ok=$false; error="The change could not be saved - see the log." } }
            Write-Log "Removed: $(@($gone | ForEach-Object { $_.Name }) -join ', ') (web, $User)"
            Publish-WebSnapshot -Force; return @{ ok=$true }
        }
        'enable' {
            $on = [bool](Get-Prop $Body 'on' $true)
            foreach ($i in $script:Items) { if ($i.Id -in $ids -and [bool]$i.Enabled -ne $on) { $i.Enabled = $on; $script:ItemState[$i.Id].NextCheckTime = Get-Date; Write-Log "$(if ($on) { 'Enabled' } else { 'Disabled' }): $($i.Name) (web, $User)" } }
            if (-not (Save-AppConfig)) { return @{ ok=$false; error="The change could not be saved - see the log." } }
            Start-DueChecks; Publish-WebSnapshot -Force; return @{ ok=$true }
        }
        'check' {
            foreach ($i in $script:Items) { if ($i.Id -in $ids) { Ensure-ItemState -Item $i; $script:ItemState[$i.Id].NextCheckTime = Get-Date } }
            Start-DueChecks; return @{ ok=$true }
        }
        'checkall' { Request-CheckAll; return @{ ok=$true } }
        'snooze' {
            $min = ConvertTo-IntInRange (Get-Prop $Body 'minutes' 0) 0 0 43200
            foreach ($i in $script:Items) {
                if ($i.Id -notin $ids) { continue }
                Ensure-ItemState -Item $i
                $script:ItemState[$i.Id].SnoozeUntil = if ($min -gt 0) { (Get-Date).AddMinutes($min) } else { $null }
                $script:ItemState[$i.Id].HoldLogged = ""
                Write-Log "$($i.Name): alerts $(if ($min -gt 0) { "snoozed for $min minutes" } else { 'back on' }) (by $User)"
            }
            $script:StateDirty = $true; $script:UiDirty = $true; Publish-WebSnapshot -Force; return @{ ok=$true }
        }
        'restart' {
            $i = if ($ids.Count) { Get-ItemById $ids[0] } else { $null }
            if (-not $i) { return @{ ok=$false; error="That item no longer exists." } }
            if (Test-JobRunning -ItemId $i.Id -KindLike 'restart*') { return @{ ok=$false; error="A restart is already in progress." } }
            Write-Log "$($i.Name): manual restart requested by $User"
            Start-PoolJob -Kind 'restart-manual' -Item $i -Cmd $Cmd
            return $null
        }
        'maintenance' { Set-Maintenance -Minutes (ConvertTo-IntInRange (Get-Prop $Body 'minutes' 0) 0 0 43200) -By $User; Publish-WebSnapshot -Force; return @{ ok=$true } }
        default { return @{ ok=$false; error="Unknown action '$Op'" } }
    }
}

# The dashboard data, rebuilt only when something changed AND somebody has the page open.
function Publish-WebSnapshot { param([switch]$Force)
    if ($script:UiDirty) { $script:SnapshotDirty = $true }
    if (-not $script:Web.Running) { return }
    if (-not $Force) {
        if (((Get-Date) - $script:Web.LastSeen).TotalSeconds -gt 60) { return }
        if (-not $script:SnapshotDirty) { return }
        if (((Get-Date) - $script:LastSnapshotAt).TotalSeconds -lt 2) { return }
    }
    $items = New-Object System.Collections.ArrayList
    $today = (Get-Date).Date
    foreach ($it in $script:Items) {
        Ensure-ItemState -Item $it
        $st = $script:ItemState[$it.Id]; $o = [ordered]@{}
        foreach ($p in $it.PSObject.Properties) { if ($p.Name -notlike 'Encrypted*') { $o[$p.Name] = $p.Value } }
        $o['hasVMPassword'] = [bool]$it.EncryptedVMPassword; $o['hasRunAsPassword'] = [bool]$it.EncryptedRunAsPassword
        $o['typeLabel'] = Get-TypeLabel $it.Type; $o['targetLabel'] = Get-TargetLabel $it
        $o['status'] = if (-not $it.Enabled) { "Disabled" } else { "$($st.LastStatus)" }
        $o['detail'] = "$($st.LastMessage)"; $o['ms'] = $st.LastResponseMs
        $o['last'] = ConvertTo-IsoText $st.LastChecked; $o['next'] = ConvertTo-IsoText $st.NextCheckTime; $o['since'] = ConvertTo-IsoText $st.DownSince
        $o['fails'] = [int]$st.ConsecutiveFailures; $o['emailed'] = [bool]$st.EmailSentForIncident
        $o['snooze'] = if ($st.SnoozeUntil -and (Get-Date) -lt $st.SnoozeUntil) { ConvertTo-IsoText $st.SnoozeUntil } else { $null }
        $o['up30'] = Get-HistoryPercent -Id $it.Id -Days 30
        $o['spark'] = $st.Samples.ToArray()
        $h = $script:History[$it.Id]; $days = @($null) * 30
        if ($h) { for ($d = 0; $d -lt 30; $d++) { $k = $today.AddDays($d - 29).ToString("yyyy-MM-dd"); if ($h.ContainsKey($k) -and $h[$k][0] -gt 0) { $days[$d] = [Math]::Floor(10000.0 * $h[$k][1] / $h[$k][0]) / 100 } } }
        $o['days'] = [object[]]$days
        [void]$items.Add($o)
    }
    $inc = New-Object System.Collections.ArrayList
    for ($i = $script:Incidents.Count - 1; $i -ge 0 -and $inc.Count -lt 200; $i--) { $x = $script:Incidents[$i]; [void]$inc.Add([ordered]@{ id=$x.Id; name=$x.Name; type=(Get-TypeLabel $x.Type); detail=$x.Detail; start=(ConvertTo-IsoText $x.Start); end=(ConvertTo-IsoText $x.End) }) }
    $snap = [ordered]@{
        v = $script:Web.Version + 1; machine = (Get-InstanceName); app = $script:AppVersion; now = (ConvertTo-IsoText (Get-Date))
        paused = [bool]$script:IsPaused; experimental = [bool]$script:General.ExperimentalFeaturesEnabled
        maintenance = $(if (Test-InMaintenance) { ConvertTo-IsoText $script:MaintenanceUntil } else { $null }); maintenanceBy = $script:MaintenanceBy
        graceUntil = $(if (Test-InStartupGracePeriod) { ConvertTo-IsoText ((Get-SystemBootTime).AddMinutes([int]$script:General.StartupGraceMinutes)) } else { $null })
        emailReady = [bool]($script:Email.SmtpServer -and $script:Email.To)
        emailError = $(if ($script:LastEmail -and -not $script:LastEmail.Ok) { "$($script:LastEmail.Error)" } else { $null })
        items = $items.ToArray(); incidents = $inc.ToArray()
    }
    $script:Web.Snapshot = ($snap | ConvertTo-Json -Depth 6 -Compress); $script:Web.Version = $snap.v
    $script:LastSnapshotAt = Get-Date; $script:SnapshotDirty = $false
}

$script:WebPage = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Watchdog</title>
<link rel="icon" id="fav" href="data:,">
<style>
:root{--bg:#f5f7f9;--card:#fff;--line:#e0e3e7;--hair:#edeff2;--text:#282c34;--mut:#69707b;--acc:#2474c6;--accbg:#e2eefb;--hover:#f3f6fa;
--up:#0f6e56;--upbg:#e1f5ee;--updot:#2ecc71;--warn:#854f0b;--warnbg:#faeeda;--wdot:#e6a014;--down:#a32d2d;--downbg:#fcebeb;--ddot:#e74c3c;--off:#5a6068;--offbg:#eceef1;--odot:#8c929b;--field:#fff;--shadow:0 8px 30px rgba(20,26,34,.18)}
:root[data-theme=dark]{--bg:#0f1216;--card:#161b21;--line:#2a3039;--hair:#20262e;--text:#e6e9ee;--mut:#98a2af;--acc:#6aaeff;--accbg:#1c2a3d;--hover:#1b2129;
--up:#5fdc9a;--upbg:#12301f;--warn:#e9b94d;--warnbg:#33270d;--down:#ff8a81;--downbg:#3a1917;--off:#a3adb8;--offbg:#242a32;--field:#0f1317;--shadow:0 8px 30px rgba(0,0,0,.55)}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:14px/1.45 "Segoe UI",system-ui,sans-serif}
button,input,select,textarea{font:inherit;color:inherit}
[hidden]{display:none!important}
header{background:#161a21;color:#fff;padding:0 24px;min-height:66px;display:flex;align-items:center;gap:14px;flex-wrap:wrap}
.logo{width:30px;height:30px;flex:none}
.brand b{display:block;font-size:18px;font-weight:600;line-height:1.2}.brand span{color:#9aa2ae;font-size:12.5px}
.hr{margin-left:auto;display:flex;align-items:center;gap:12px;flex-wrap:wrap;color:#9aa2ae;font-size:12.5px;padding:8px 0}
.pill{border-radius:20px;padding:5px 16px;font-weight:600;color:#fff;background:#646b75;font-size:13px}
.pill.up{background:#1b9a54}.pill.warn{background:#a86d00}.pill.down{background:#d23c2c}
nav{background:#1e232b;padding:0 24px;display:flex;gap:4px;overflow-x:auto}
nav button{background:none;border:0;border-bottom:3px solid transparent;color:#b3bac4;padding:10px 14px;cursor:pointer}
nav button:hover{color:#fff}nav button[aria-selected=true]{color:#fff;border-color:#4ea1f3;font-weight:600}
main{max-width:1440px;margin:0 auto;padding:20px 24px 48px}
.btn{border:1px solid var(--line);background:var(--card);border-radius:5px;padding:6px 13px;cursor:pointer;white-space:nowrap}
.btn:hover{background:var(--hover)}.btn:disabled{opacity:.5;cursor:default}
.btn.pri{background:#2474c6;border-color:#2474c6;color:#fff}.btn.pri:hover{background:#1d63ab}
.btn.bad{color:var(--down)}header .btn{background:#2d333d;border-color:#3e4550;color:#e6e9ee}header .btn:hover{background:#3a414d}
:focus-visible{outline:2px solid #4ea1f3;outline-offset:2px}
.banner{border:1px solid var(--line);border-left:4px solid var(--wdot);background:var(--card);padding:10px 14px;margin-bottom:12px;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
.banner.bad{border-left-color:var(--ddot)}.banner .btn{margin-left:auto}
.cards{display:grid;grid-template-columns:repeat(4,minmax(0,170px));gap:12px;margin-bottom:18px}
.card{background:var(--card);border:1px solid var(--line);border-left:3px solid var(--c);padding:10px 16px 12px;text-align:left;cursor:pointer}
.card small{display:block;color:var(--mut);font-weight:600;font-size:11.5px;letter-spacing:.03em}.card b{font-size:25px;font-weight:600;line-height:1.3}
.card[aria-pressed=true]{background:var(--accbg)}
.bar{display:flex;gap:8px;align-items:center;margin-bottom:10px;flex-wrap:wrap}.bar h2{margin:0 auto 0 0;font-size:16px;font-weight:600}
input[type=text],input[type=password],input[type=number],select{background:var(--field);border:1px solid var(--line);border-radius:4px;padding:6px 9px;min-width:0}
.box{background:var(--card);border:1px solid var(--line);overflow-x:auto}
table{border-collapse:collapse;width:100%}
th{font-size:11.5px;color:var(--mut);font-weight:600;text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);white-space:nowrap}
th button{all:unset;cursor:pointer}th button:focus-visible{outline:2px solid #4ea1f3}
td{padding:9px 10px;border-bottom:1px solid var(--hair);vertical-align:middle}
tbody tr:last-child td{border-bottom:0}
#rows tr{cursor:pointer}#rows tr:hover{background:var(--hover)}
#rows td:nth-last-child(6){min-width:210px}#rows td.x{white-space:nowrap}.nm{font-weight:600;overflow-wrap:anywhere}.sub{color:var(--mut);font-size:12.5px;overflow-wrap:anywhere}
.st{display:inline-flex;align-items:center;gap:6px;border-radius:12px;padding:2px 10px;font-size:12.5px;font-weight:600;white-space:nowrap}
.st i{width:7px;height:7px;border-radius:50%}
.st.Up{background:var(--upbg);color:var(--up)}.st.Up i{background:var(--updot)}.st.Warning{background:var(--warnbg);color:var(--warn)}.st.Warning i{background:var(--wdot)}
.st.Down{background:var(--downbg);color:var(--down)}.st.Down i{background:var(--ddot)}.st.Disabled,.st.Unknown{background:var(--offbg);color:var(--off)}.st.Disabled i,.st.Unknown i{background:var(--odot)}
.days{display:flex;gap:2px;height:20px}.days i{width:4px;background:var(--line);border-radius:1px}.days .g{background:var(--updot)}.days .a{background:var(--wdot)}.days .r{background:var(--ddot)}
.big .days{height:36px;gap:3px}.big .days i{flex:1;width:auto}
.num{font-variant-numeric:tabular-nums;white-space:nowrap}
.empty{padding:44px 16px;text-align:center;color:var(--mut)}.empty .btn{margin-top:12px}
.drawer{position:fixed;top:0;right:0;bottom:0;width:min(480px,100vw);background:var(--card);border-left:1px solid var(--line);box-shadow:var(--shadow);padding:20px;overflow-y:auto;z-index:20}
.drawer h2{margin:0;font-size:18px;overflow-wrap:anywhere}.drawer h3,.sec h3{font-size:14px;margin:22px 0 8px}
.top{display:flex;gap:10px;align-items:flex-start;justify-content:space-between;margin-bottom:8px}
.acts{display:flex;gap:8px;flex-wrap:wrap;margin-top:14px}
dl{display:grid;grid-template-columns:auto 1fr;gap:6px 16px;margin:0}dt{color:var(--mut)}dd{margin:0;overflow-wrap:anywhere}
dialog{border:1px solid var(--line);background:var(--card);color:var(--text);padding:0;width:min(620px,calc(100vw - 24px));box-shadow:var(--shadow);border-radius:6px}
dialog::backdrop{background:rgba(10,14,20,.5)}
.dh{padding:16px 20px;border-bottom:1px solid var(--line);font-size:16px;font-weight:600}.db{padding:16px 20px;max-height:calc(100vh - 190px);overflow-y:auto}.df{padding:12px 20px;border-top:1px solid var(--line);display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap}
.df .l{margin-right:auto}
.f{display:grid;grid-template-columns:190px 1fr;gap:4px 14px;align-items:center;margin-bottom:12px}
.f .hint{grid-column:2;color:var(--mut);font-size:12.5px}.f input[type=text],.f input[type=password],.f select{width:100%}.f input[type=number]{width:110px}
.f .in{display:flex;gap:8px;align-items:center;min-width:0}.ck{display:flex;gap:9px;align-items:flex-start;margin-bottom:12px}.ck input{margin:4px 0 0}.ck .hint{display:block;color:var(--mut);font-size:12.5px}
fieldset{border:0;border-top:1px solid var(--hair);margin:16px 0 0;padding:12px 0 0;min-width:0}legend{font-weight:600;padding:0 8px 0 0}
.msg{padding:9px 12px;margin-top:6px;border-radius:4px;background:var(--offbg);overflow-wrap:anywhere}.msg.ok{background:var(--upbg);color:var(--up)}.msg.warn{background:var(--warnbg);color:var(--warn)}.msg.bad{background:var(--downbg);color:var(--down)}
.sec{background:var(--card);border:1px solid var(--line);padding:4px 20px 14px;margin-bottom:16px;max-width:760px}
.save{position:sticky;bottom:0;background:var(--bg);padding:12px 0;display:flex;gap:10px;align-items:center;max-width:760px}
#log{font:12.5px/1.6 Consolas,monospace;padding:10px 14px;height:calc(100vh - 230px);min-height:260px;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere}
#log .Bad{color:var(--down)}#log .Good{color:var(--up)}#log .Warn{color:var(--warn)}
#toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%);background:#161a21;color:#fff;padding:10px 18px;border-radius:5px;box-shadow:var(--shadow);z-index:60;max-width:calc(100vw - 32px)}#toast.bad{background:#a32d2d}
.menu{position:relative}.menu>div{position:absolute;right:0;top:calc(100% + 6px);background:var(--card);color:var(--text);border:1px solid var(--line);box-shadow:var(--shadow);z-index:30;min-width:190px;padding:5px;border-radius:5px}
.menu>div button{display:block;width:100%;text-align:left;border:0;background:none;padding:7px 11px;cursor:pointer;border-radius:3px}.menu>div button:hover{background:var(--hover)}
.acts .menu>div{left:0;right:auto}
@media(max-width:860px){header,nav{padding-left:16px;padding-right:16px}main{padding:16px 16px 40px}.cards{grid-template-columns:repeat(2,1fr)}.hr{margin-left:0;width:100%}.opt{display:none}
#rows td,#rows tr{display:block;border:0;padding:2px 0}#rows tr{padding:12px 14px;border-bottom:1px solid var(--hair);position:relative}#thead{display:none}#rows td.sel{position:absolute;right:14px;top:14px}#rows td.x{display:none}#rows td:nth-last-child(6){min-width:0;padding-right:30px}
.f{grid-template-columns:1fr}.f .hint{grid-column:1}.bar h2{width:100%}#filter{flex:1}}
@media(prefers-reduced-motion:no-preference){.drawer{animation:s .16s ease-out}@keyframes s{from{transform:translateX(24px);opacity:0}}}
</style>
</head>
<body>
<header>
<svg class="logo" viewBox="0 0 30 30" aria-hidden="true"><circle cx="15" cy="15" r="12.5" fill="none" stroke="#2ecc71" stroke-width="2.2"/><circle cx="15" cy="15" r="4.6" fill="#2ecc71"/></svg>
<div class="brand"><b>Watchdog</b><span id="mach">&nbsp;</span></div>
<div class="hr"><span id="who"></span><span id="upd"></span><button class="btn" id="theme" type="button">Dark</button>
<div id="mmenu" hidden></div><span class="pill" id="pill">Connecting</span></div>
</header>
<nav role="tablist" id="nav"></nav>
<main>
<div id="banners" aria-live="polite"></div>
<section id="p-dash">
<div class="cards" id="cards"></div>
<div class="bar"><h2 id="ttl">Monitored items</h2>
<span id="bulk" class="bar" style="margin:0" hidden></span>
<input type="text" id="filter" placeholder="Filter" aria-label="Filter items">
<button class="btn adm" id="chkall" type="button">Check all now</button>
<button class="btn pri adm" id="add" type="button">Add item</button></div>
<div class="box"><table id="tbl"><thead id="thead"></thead><tbody id="rows"></tbody></table><div class="empty" id="empty" hidden></div></div>
</section>
<section id="p-hist" hidden><div class="bar"><h2>Outages</h2><input type="text" id="hfilter" placeholder="Filter" aria-label="Filter outages"></div>
<div class="box"><table><thead><tr><th>ITEM</th><th>STARTED</th><th>LASTED</th><th>REASON</th></tr></thead><tbody id="hrows"></tbody></table><div class="empty" id="hempty" hidden>No outages recorded.</div></div></section>
<section id="p-log" hidden><div class="bar"><h2>Log</h2><label><input type="checkbox" id="lprob"> Problems only</label><label><input type="checkbox" id="lfollow" checked> Follow</label>
<input type="text" id="lfilter" placeholder="Filter" aria-label="Filter log"><button class="btn" id="lcopy" type="button">Copy</button></div><div class="box" id="log" tabindex="0"></div></section>
<section id="p-set" hidden></section>
</main>
<aside class="drawer" id="drawer" aria-label="Item details" hidden></aside>
<dialog id="dlg"></dialog>
<div id="toast" role="status" hidden></div>
<script>
"use strict";
(function(){
var $=function(i){return document.getElementById(i)},S=null,ver="",tab="dash",sel={},open=null,only="",sort={k:"prob",d:1},lost=null,cfg=null,seen=0;
function h(t,p){var e=document.createElement(t),i,k;for(k in p||{}){if(p[k]===undefined||p[k]===null)continue;
 if(k==="on")for(i in p.on)e.addEventListener(i,p.on[i]);else if(k==="cls")e.className=p[k];else if(k in e&&k!=="list")e[k]=p[k];else e.setAttribute(k,p[k])}
 for(i=2;i<arguments.length;i++)add(e,arguments[i]);return e}
function add(e,c){if(c===null||c===undefined||c===false)return;if(Array.isArray(c))c.forEach(function(x){add(e,x)});else e.appendChild(typeof c==="object"?c:document.createTextNode(String(c)))}
function fill(e){e.textContent="";for(var i=1;i<arguments.length;i++)add(e,arguments[i])}
function btn(t,f,c){return h("button",{type:"button",cls:"btn "+(c||""),on:{click:f}},t)}
var arr=function(x){if(x&&Array.isArray(x.value)&&"Count" in x)x=x.value;return Array.isArray(x)?x:(x===null||x===undefined?[]:[x])}; /* PowerShell 5.1 sometimes wraps a list as {value,Count} */
function toast(m,bad){var t=$("toast");t.textContent=m;t.className=bad?"bad":"";t.hidden=false;clearTimeout(toast.t);toast.t=setTimeout(function(){t.hidden=true},bad?7000:3000)}
function get(u){return fetch(u,{credentials:"same-origin",cache:"no-store"}).then(function(r){return r.ok?r.json():r.text().then(function(t){throw new Error(t||("Error "+r.status))})})}
function act(op,b,quiet){return fetch("/api/do/"+op,{method:"POST",credentials:"same-origin",headers:{"Content-Type":"application/json","X-Watchdog":"1"},body:JSON.stringify(b||{})})
 .then(function(r){return r.json()}).catch(function(){return{ok:false,error:"Could not reach Watchdog."}}).then(function(r){if(!r.ok&&!quiet)toast(r.error||"That didn't work.",true);soon();return r})}
function soon(){[300,1500,4000].forEach(function(t){setTimeout(poll,t)})}
var admin=function(){return S&&S.role==="admin"};
function ago(d){if(!d)return"-";var s=Math.max(0,(Date.now()-new Date(d))/1000);return s<60?Math.floor(s)+"s ago":s<3600?Math.floor(s/60)+"m ago":s<86400?Math.floor(s/3600)+"h ago":Math.floor(s/86400)+"d ago"}
function span(ms){var m=Math.floor(ms/60000);if(m<1)return"under a minute";if(m<60)return m+" min";var o=Math.floor(m/60);if(o<24)return o+" h "+(m%60)+" min";return Math.floor(o/24)+" d "+(o%24)+" h"}
function when(d){if(!d)return"-";d=new Date(d);var t=d.toLocaleTimeString([],{hour:"2-digit",minute:"2-digit"});return d.toDateString()===new Date().toDateString()?t:d.toLocaleDateString([],{weekday:"short",day:"numeric",month:"short"})+" "+t}
var badge=function(s){return h("span",{cls:"st "+s},h("i"),s==="Unknown"?"Checking":s)};

/* ---- polling ---- */
var busy=false;
function poll(){if(busy)return;busy=true;return get("/api/state?v="+ver).then(function(r){lost=null;seen=Date.now();if(!r.same){r.items=arr(r.items);r.incidents=arr(r.incidents);S=r;ver=r.v;draw()}else head()})
 .catch(function(e){if(!lost)lost={at:Date.now(),m:e.message};head()}).then(function(){busy=false})}
setInterval(function(){if(!document.hidden){poll();if(tab==="log")log()}},5000);
document.addEventListener("visibilitychange",function(){if(!document.hidden)poll()});

/* ---- header ---- */
function counts(){var c={Up:0,Warning:0,Down:0,Disabled:0,Unknown:0};S.items.forEach(function(i){c[i.status]=(c[i.status]||0)+1});return c}
function menu(label,opts,cls){var d=h("div",{hidden:true}),b=btn(label,function(e){e.stopPropagation();var was=d.hidden;closeMenus();d.hidden=!was},cls);b.setAttribute("aria-haspopup","true");
 opts.forEach(function(o){add(d,h("button",{type:"button",on:{click:function(){d.hidden=true;o[1]()}}},o[0]))});return h("div",{cls:"menu"},b,d)}
function closeMenus(){document.querySelectorAll(".menu>div").forEach(function(x){x.hidden=true})}
document.addEventListener("click",closeMenus);
var lastMaint;
function head(){
 var p=$("pill"),b=$("banners");fill(b);
 if(lost){p.className="pill";p.textContent="No connection";add(b,h("div",{cls:"banner bad"},h("span",{},S?"Lost contact with Watchdog "+ago(lost.at)+". What you see below may be out of date. Retrying.":lost.m)));document.title="? Watchdog";if(!S)return}
 if(!S)return;
 var c=counts(),n=S.items.length,t,k="";
 if(!n)t="Nothing monitored yet";else if(S.paused)t="Paused";else if(c.Down){t=c.Down+" down";k="down"}else if(c.Warning){t=c.Warning+" warning";k="warn"}else if(!c.Up)t=c.Unknown?"Checking":"All disabled";else{t="All healthy";k="up"}
 if(!lost){p.textContent=t;p.className="pill "+k;document.title=(c.Down?"("+c.Down+" down) ":"")+"Watchdog - "+S.machine}
 $("fav").href="data:image/svg+xml,"+encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="7" fill="'+({up:"#2ecc71",warn:"#e6a014",down:"#e74c3c"}[lost?"":k]||"#8c929b")+'"/></svg>');
 $("mach").textContent=S.machine+" - v"+S.app;$("who").textContent=S.user+(S.role==="viewer"?" (view only)":"");$("upd").textContent="Updated "+new Date(seen||Date.now()).toLocaleTimeString();
 if(S.maintenance)add(b,h("div",{cls:"banner"},h("span",{},h("b",{},"Maintenance mode")," until "+when(S.maintenance)+(S.maintenanceBy?" (started by "+S.maintenanceBy+")":"")+". Checks continue, but alerts and auto-restarts are held."),admin()&&btn("End now",function(){act("maintenance",{minutes:0})})));
 if(S.graceUntil)add(b,h("div",{cls:"banner"},"This server restarted recently. Alerts and auto-restarts start at "+when(S.graceUntil)+"."));
 if(S.paused)add(b,h("div",{cls:"banner bad"},"Monitoring is paused from the Watchdog window on the server. Nothing is being checked."));
 if(S.emailError)add(b,h("div",{cls:"banner bad"},h("span",{},h("b",{},"The last email failed. "),S.emailError),admin()&&btn("Email settings",function(){go("set")})));
 else if(!S.emailReady&&n)add(b,h("div",{cls:"banner"},"Email isn't set up, so nobody will be told when something goes down.",admin()&&btn("Email settings",function(){go("set")})));
 var m=S.maintenance?"1":"0",mm=$("mmenu");mm.hidden=!admin();
 if(m!==lastMaint){lastMaint=m;fill(mm,menu(S.maintenance?"Maintenance on":"Maintenance",(S.maintenance?[["End now",0]]:[]).concat([["For 30 minutes",30],["For 1 hour",60],["For 2 hours",120],["For 4 hours",240],["Until 8 am",mins8()]]).map(function(o){return[o[0],function(){act("maintenance",{minutes:o[1]===0?0:(o[0]==="Until 8 am"?mins8():o[1])})}]})))}
}
function mins8(){var d=new Date();d.setHours(8,0,0,0);if(d<=new Date())d.setDate(d.getDate()+1);return Math.max(1,Math.ceil((d-new Date())/60000))}

/* ---- dashboard ---- */
var rank={Down:0,Warning:1,Unknown:2,Up:3,Disabled:4};
var cols=[["STATUS","prob"],["NAME","name"],["TYPE","typeLabel"],["30 DAYS","up30"],["RESPONSE","ms"],["DETAIL","detail"],["LAST CHECK","last"]];
function daybars(i){return h("div",{cls:"days",title:i.up30===null?"No history yet":i.up30+"% over 30 days"},arr(i.days).map(function(v){return h("i",{cls:v===null?"":v>=99.9?"g":v>=95?"a":"r"})}))}
function svg(w,ht,vals){var n="http://www.w3.org/2000/svg",s=document.createElementNS(n,"svg");s.setAttribute("viewBox","0 0 "+w+" "+ht);s.setAttribute("width",w);s.setAttribute("height",ht);s.setAttribute("aria-hidden","true");
 if(vals.length>1){var mx=Math.max.apply(null,vals.concat([1])),l=document.createElementNS(n,"polyline");l.setAttribute("fill","none");l.setAttribute("stroke","currentColor");l.setAttribute("stroke-width","1.4");l.setAttribute("points",vals.map(function(v,i){return(i*w/(vals.length-1)).toFixed(1)+","+(ht-1.5-(ht-3)*v/mx).toFixed(1)}).join(" "));s.appendChild(l)}s.style.color="var(--acc)";return s}
function shown(){var f=$("filter").value.trim().toLowerCase(),r=S.items.filter(function(i){return(!only||i.status===only)&&(!f||(i.Name+" "+i.targetLabel+" "+i.typeLabel+" "+i.detail+" "+i.status).toLowerCase().indexOf(f)>=0)});
 r.sort(function(a,b){var x,y;if(sort.k==="prob"){x=rank[a.status];y=rank[b.status]}else if(sort.k==="name"){x=a.Name.toLowerCase();y=b.Name.toLowerCase()}else{x=a[sort.k];y=b[sort.k]}
  if(x===null||x===undefined)x=-1;if(y===null||y===undefined)y=-1;return(x<y?-1:x>y?1:0)*sort.d||a.Name.localeCompare(b.Name)});return r}
function draw(){head();if(!S)return;
 document.querySelectorAll(".adm").forEach(function(e){e.hidden=!admin()});
 var ids={};S.items.forEach(function(i){ids[i.Id]=1});Object.keys(sel).forEach(function(k){if(!ids[k])delete sel[k]});
 var c=counts();fill($("cards"),[["UP","Up","--updot"],["WARNING","Warning","--wdot"],["DOWN","Down","--ddot"],["DISABLED","Disabled","--odot"]].map(function(x){
  var e=h("button",{type:"button",cls:"card","aria-pressed":String(only===x[1]),title:only===x[1]?"Show everything":"Show only these",on:{click:function(){only=only===x[1]?"":x[1];draw()}}},h("small",{},x[0]),h("b",{},c[x[1]]));e.style.setProperty("--c","var("+x[2]+")");return e}));
 table();hist();if(open)drawer()}
function table(){var r=shown();
 fill($("thead"),h("tr",{},admin()&&h("th",{},h("input",{type:"checkbox","aria-label":"Select all",checked:r.length>0&&r.every(function(i){return sel[i.Id]}),on:{change:function(e){r.forEach(function(i){if(e.target.checked)sel[i.Id]=1;else delete sel[i.Id]});table()}}})),
  cols.map(function(c){var on=sort.k===c[1];return h("th",{"aria-sort":on?(sort.d>0?"ascending":"descending"):undefined},h("button",{type:"button",on:{click:function(){if(on)sort.d=-sort.d;else sort={k:c[1],d:1};table()}}},c[0]+(on?(sort.d>0?" \u2191":" \u2193"):"")))})));
 fill($("rows"),r.map(function(i){return h("tr",{tabIndex:0,on:{click:function(){show(i.Id)},keydown:function(e){if(e.target===e.currentTarget&&(e.key==="Enter"||e.key===" ")){e.preventDefault();show(i.Id)}}}},
  admin()&&h("td",{cls:"sel",on:{click:function(e){e.stopPropagation()}}},h("input",{type:"checkbox","aria-label":"Select "+i.Name,checked:!!sel[i.Id],on:{change:function(e){if(e.target.checked)sel[i.Id]=1;else delete sel[i.Id];table()}}})),
  h("td",{},badge(i.status)),h("td",{},h("div",{cls:"nm"},i.Name),h("div",{cls:"sub"},i.targetLabel)),h("td",{cls:"x"},i.typeLabel),
  h("td",{cls:"x"},daybars(i),h("div",{cls:"sub num"},i.up30===null?"-":i.up30+"%")),h("td",{cls:"x num"},svg(70,18,arr(i.spark)),h("div",{cls:"sub"},i.ms===null?"-":i.ms+" ms")),
  h("td",{},i.snooze&&h("div",{cls:"sub"},"Snoozed until "+when(i.snooze)),i.detail||"-",i.since&&h("div",{cls:"sub"},"For "+span(Date.now()-new Date(i.since)))),h("td",{cls:"x num sub",title:i.last?new Date(i.last).toLocaleString():""},ago(i.last)))}));
 var e=$("empty");e.hidden=r.length>0;$("tbl").hidden=!r.length;
 if(!r.length)fill(e,S.items.length?"Nothing matches.":"Nothing is being monitored yet.",h("br"),S.items.length?btn("Show everything",function(){only="";$("filter").value="";draw()}):admin()&&btn("Add the first item",function(){edit(null)},"pri"));
 var ids=Object.keys(sel),b=$("bulk");b.hidden=!ids.length||!admin();
 if(ids.length)fill(b,h("span",{cls:"sub"},ids.length+" selected"),btn("Check",function(){act("check",{ids:ids})}),btn("Enable",function(){act("enable",{ids:ids,on:true})}),btn("Disable",function(){act("enable",{ids:ids,on:false})}),btn("Delete",function(){del(ids)},"bad"));
 $("ttl").textContent=only?"Showing: "+only.toLowerCase():"Monitored items"}
$("filter").addEventListener("input",function(){if(S)table()});
$("chkall").onclick=function(){act("checkall").then(function(r){if(r.ok)toast("Checking everything")})};
$("add").onclick=function(){edit(null)};

/* ---- details ---- */
var item=function(id){return S.items.filter(function(i){return i.Id===id})[0]};
function show(id){open=id;drawer();$("drawer").querySelector("button").focus()}
function hide(){open=null;$("drawer").hidden=true}
function drawer(){var i=item(open),d=$("drawer");if(!i){hide();return}if(d.querySelector(".menu>div:not([hidden])"))return;
 var foc=d.contains(document.activeElement)?document.activeElement.textContent:null,top=d.scrollTop;
 var canR=["Service","Process","VMState","VMService","VMProcess"].indexOf(i.Type)>=0,running=i.status==="Up",sp=arr(i.spark);
 fill(d,h("div",{cls:"top"},h("div",{},h("h2",{},i.Name),h("div",{cls:"sub"},i.typeLabel+" - "+i.targetLabel)),btn("Close",hide)),
  badge(i.status),h("div",{cls:"msg "+({Up:"ok",Warning:"warn",Down:"bad"}[i.status]||"")},i.detail||"Not checked yet"),
  admin()&&h("div",{cls:"acts"},i.Enabled&&btn("Check now",function(){act("check",{ids:[i.Id]}).then(function(r){if(r.ok)toast("Checking")})}),btn("Edit",function(){edit(i)}),
   canR&&(i.Type==="Service"||!running)&&btn(running?"Restart service":"Start it",function(){var go2=function(){toast("Working on it");act("restart",{ids:[i.Id]}).then(function(r){if(r.ok)toast(r.detail)})};if(running)ask("Restart "+i.Name+"?","The service will stop for a moment. Anyone using it will be interrupted.","Restart",go2);else go2()}),
   i.Enabled&&menu(i.snooze?"Snoozed":"Snooze alerts",(i.snooze?[["Turn alerts back on",0]]:[]).concat([["For 1 hour",60],["For 8 hours",480],["For 1 day",1440],["For 1 week",10080]]).map(function(o){return[o[0],function(){act("snooze",{ids:[i.Id],minutes:o[1]})}]})),
   btn(i.Enabled?"Disable":"Enable",function(){act("enable",{ids:[i.Id],on:!i.Enabled})}),btn("Duplicate",function(){var c=JSON.parse(JSON.stringify(i));c.Id="";c.Name+=" (copy)";c.hasVMPassword=c.hasRunAsPassword=false;edit(c)}),btn("Delete",function(){del([i.Id])},"bad")),
  h("h3",{},"Last 30 days"+(i.up30===null?"":": "+i.up30+"% up")),h("div",{cls:"big"},daybars(i)),
  sp.length>1&&[h("h3",{},"Response time"),svg(430,60,sp),h("div",{cls:"sub num"},"Now "+i.ms+" ms, highest of the last "+sp.length+" checks "+Math.max.apply(null,sp)+" ms")],
  h("h3",{},"Details"),h("dl",{},[i.since&&["Since",when(i.since)+" ("+span(Date.now()-new Date(i.since))+")"],i.fails>0&&["Failed checks",i.fails+(i.emailed?", alert sent":", no alert sent yet")],["Last check",ago(i.last)],i.Enabled&&["Next check",when(i.next)],["Checks every",every(i.CheckIntervalSec)],
   ["Alerts after",i.FailuresBeforeEmail+(i.FailuresBeforeEmail===1?" failed check":" failed checks")],["Repeats",i.RenotifyMinutes?"every "+every(i.RenotifyMinutes*60):"no, once per outage"],canR&&["Auto-restart",i.AutoRestart?"up to "+i.RestartAttempts+" times":"off"]].filter(Boolean).map(function(x){return[h("dt",{},x[0]),h("dd",{},x[1])]})),
  h("h3",{},"Recent outages"),outs(S.incidents.filter(function(x){return x.id===i.Id}).slice(0,10)));
 d.hidden=false;d.scrollTop=top;if(foc)[].some.call(d.querySelectorAll("button"),function(b){if(b.textContent===foc){b.focus({preventScroll:true});return true}})}
function every(s){return s%86400===0?s/86400+(s===86400?" day":" days"):s%3600===0?s/3600+(s===3600?" hour":" hours"):s%60===0?s/60+" min":s+" seconds"}
function outs(l){return l.length?h("dl",{},l.map(function(x){return[h("dt",{},when(x.start)),h("dd",{},(x.end?span(new Date(x.end)-new Date(x.start)):"ongoing")+" - "+x.detail)]})):h("div",{cls:"sub"},"None recorded.")}
function hist(){if(tab!=="hist")return;var f=$("hfilter").value.trim().toLowerCase(),l=S.incidents.filter(function(x){return!f||(x.name+" "+x.detail).toLowerCase().indexOf(f)>=0});
 fill($("hrows"),l.map(function(x){return h("tr",{},h("td",{},h("div",{cls:"nm"},x.name),h("div",{cls:"sub"},x.type)),h("td",{cls:"num"},when(x.start)),h("td",{cls:"num"},x.end?span(new Date(x.end)-new Date(x.start)):badge("Down")),h("td",{},x.detail))}));$("hempty").hidden=l.length>0}
$("hfilter").addEventListener("input",hist);

/* ---- dialogs ---- */
var dlg=$("dlg");
function ask(t,m,yes,f){fill(dlg,h("div",{cls:"dh"},t),h("div",{cls:"db"},m),h("div",{cls:"df"},btn("Cancel",function(){dlg.close()}),btn(yes,function(){dlg.close();f()},"pri")));dlg.showModal()}
function del(ids){var n=ids.map(function(x){return(item(x)||{}).Name}).join(", ");ask(ids.length===1?"Delete "+n+"?":"Delete "+ids.length+" items?",(ids.length>1?n+". ":"")+"Their history goes too. This can't be undone from here.","Delete",function(){act("delete",{ids:ids}).then(function(r){if(r.ok){sel={};hide();toast("Deleted")}})})}
var TYPES=[["Service","Windows Service"],["Process","Process"],["Port","TCP Port"],["Ping","Ping"],["Url","HTTP(S) URL"],["Cert","TLS Certificate"],["Disk","Disk Space"],["VMState","VM State (Hyper-V)"],["BackupDrive","Backup Drive Rotation"],["VMService","VM Service (Hyper-V)"],["VMProcess","VM Process (Hyper-V)"]];
var DEF={Service:[30,3,0],Process:[30,3,0],Port:[60,3,0],Ping:[60,3,0],Url:[60,3,0],Cert:[86400,1,10080],Disk:[300,3,1440],VMState:[30,3,0],BackupDrive:[300,1,1440],VMService:[120,3,0],VMProcess:[120,3,0]};
/* key, label, kind, default, hint, picker */
var F={Service:[["Target","Service name","text","","","services"]],
 Process:[["Target","Process name","text","","For example PapercutServer","processes"],["ExePath","Program to start","text","","Full path. Needed for auto-restart."],["Arguments","Arguments","text",""],["WorkingDirectory","Working folder","text",""],["RunAsUser","Run as user","text","","Optional. For programs tied to one account, such as Plex."],["RunAsPassword","Password","pw","","","","hasRunAsPassword"]],
 Port:[["HostName","Host or IP","text","localhost"],["Port","Port","num",443,"","",1,65535]],
 Ping:[["Target","Host or IP","text",""]],
 Url:[["Url","URL","text","https://"],["ExpectedStatusCode","Expected status code","num",200,"","",100,599],["TimeoutSeconds","Timeout (seconds)","num",10,"","",1,120],["UrlContains","Page must contain","text","","Optional. Catches a site that answers but shows an error page."],["IgnoreCertErrors","Ignore certificate errors","ck",false,"For internal sites with a self-signed certificate."]],
 Cert:[["Target","URL or hostname","text",""],["Port","Port","num",443,"","",1,65535],["CertWarnDays","Warn this many days before","num",60,"","",1,730]],
 Disk:[["Target","Drive letter","text","C:","","drives"],["DiskWarnPct","Warn below (% free)","num",15,"","",1,99],["DiskCritPct","Critical below (% free)","num",5,"","",0,98]],
 VMState:[["Target","VM name","text","","Auto-restart starts the VM if it is off.","vms"]],
 BackupDrive:[["Target","Drive letter","text","E:","Give every rotation drive this same letter.","drives"],["WarnAfterDays","Expected swap every (days)","num",7,"","",1,365],["AlertAfterDays","Seriously overdue after (days)","num",10,"","",1,365]],
 VMService:[["VMName","VM name","text","","","vms"],["VMUsername","Guest username","text",""],["VMPassword","Guest password","pw","","","","hasVMPassword"],["Target","Service name in the VM","text",""]],
 VMProcess:[["VMName","VM name","text","","","vms"],["VMUsername","Guest username","text",""],["VMPassword","Guest password","pw","","","","hasVMPassword"],["Target","Process name in the VM","text",""],["ExePath","Program to start in the VM","text","","Needed for auto-restart."],["Arguments","Arguments","text",""]]};
var uid=0;
function field(f,val,store,has){var id="f"+(++uid),k=f[0],i;
 if(f[2]==="ck"){i=h("input",{type:"checkbox",id:id,checked:!!val});store[k]=function(){return i.checked};return h("div",{cls:"ck"},i,h("label",{htmlFor:id},f[1],f[4]&&h("span",{cls:"hint"},f[4])))}
 if(f[2]==="sel"){i=h("select",{id:id},f[5].map(function(o){return h("option",{value:o[0]},o[1])}));i.value=val}
 else i=h("input",{type:f[2]==="num"?"number":f[2]==="pw"?"password":"text",id:id,value:val===undefined||val===null?"":val,autocomplete:f[2]==="pw"?"new-password":"off",spellcheck:false,min:f[2]==="num"?f[6]:undefined,max:f[2]==="num"?f[7]:undefined,placeholder:f[2]==="pw"&&has?"Saved. Leave blank to keep it.":undefined});
 store[k]=function(){return f[2]==="num"?(i.value===""?null:Number(i.value)):f[2]==="pw"?i.value:i.value.trim()};
 var box=h("div",{cls:"in"},i);
 if(f[5]&&f[2]==="text"){var dl=h("datalist",{id:id+"l"});i.setAttribute("list",id+"l");add(box,dl);var got=false;
  i.addEventListener("focus",function(){if(got)return;got=true;get("/api/pick?kind="+f[5]).then(function(r){if(r.ok)fill(dl,arr(r.rows).map(function(o){return h("option",{value:o.v},o.t)}))}).catch(function(){got=false})})}
 return h("div",{cls:"f"},h("label",{htmlFor:id},f[1]),box,f[4]&&h("div",{cls:"hint"},f[4]))}
function edit(src){
 var isNew=!src||!src.Id,cur=src?JSON.parse(JSON.stringify(src)):{Type:"Service"},base={},spec={},al={},out=h("div",{"aria-live":"polite"}),body=h("div"),alertBox=h("div");
 var types=TYPES.filter(function(t){return S.experimental||!/^VM(Service|Process)$/.test(t[0])||t[0]===cur.Type});
 var tf=field(["Type","Monitor type","sel","","",types],cur.Type,base),ts=tf.querySelector("select");
 function val(k,d){return cur[k]===undefined||cur[k]===null?d:cur[k]}
 function keep(){[spec,al].forEach(function(o){Object.keys(o).forEach(function(k){if(k!=="RunAsPassword"&&k!=="VMPassword")cur[k]=o[k]()})})}
 function build(){var t=cur.Type,d=DEF[t];spec={};al={};fill(body,F[t].map(function(f){return field(f,val(f[0],f[3]),spec,f[6]&&cur[f[6]])}));
  var r=["Service","Process","VMState","VMService","VMProcess"].indexOf(t)>=0,sl=["Url","Port","Ping"].indexOf(t)>=0;
  fill(alertBox,h("fieldset",{},h("legend",{},"When it goes down"),field(["FailuresBeforeEmail","Email after (failed checks)","num",0,"","",1,100],val("FailuresBeforeEmail",d[1]),al),
   field(["RenotifyMinutes","Email again every (minutes)","num",0,"0 means tell me once.","",0,10080],val("RenotifyMinutes",d[2]),al),field(["SendRecoveryEmail","Email me when it recovers","ck"],val("SendRecoveryEmail",true),al),
   r&&field(["AutoRestart","Try to restart it automatically","ck"],val("AutoRestart",false),al),r&&field(["RestartAttempts","Restart attempts","num",0,"","",0,50],val("RestartAttempts",3),al),
   sl&&field(["WarnResponseMs","Warn if slower than (ms)","num",0,"0 means off.","",0,60000],val("WarnResponseMs",0),al)),
   h("fieldset",{},h("legend",{},"Schedule"),field(["CheckIntervalSec","Check every (seconds)","num",0,"","",5,86400],val("CheckIntervalSec",d[0]),al),field(["Enabled","Enabled","ck"],val("Enabled",true),al)))}
 ts.addEventListener("change",function(){keep();cur.Type=ts.value;["CheckIntervalSec","FailuresBeforeEmail","RenotifyMinutes","Target","HostName","Port","Url"].forEach(function(k){delete cur[k]});out.textContent="";build()});
 build();
 var nm=field(["Name","Name","text"],cur.Name||"",base);
 function collect(){keep();var o={Id:isNew?"":src.Id,Name:base.Name()};Object.keys(cur).forEach(function(k){if(/^[A-Z]/.test(k)&&!(k in o))o[k]=cur[k]});["RunAsPassword","VMPassword"].forEach(function(k){if(spec[k]&&spec[k]())o[k]=spec[k]()});return o}
 function say(m,c){fill(out,h("div",{cls:"msg "+c},m));out.scrollIntoView({block:"nearest"})}
 var tb=btn("Test this check",function(){tb.disabled=true;say("Testing...","");act("test",{item:collect()},true).then(function(r){tb.disabled=false;if(!r.ok)say(r.error,"bad");else say((r.status==="Up"?"Looks good: ":r.status==="Warning"?"Works, with a warning: ":"That check fails: ")+r.detail+" ("+r.ms+" ms)",r.status==="Up"?"ok":r.status==="Warning"?"warn":"bad")})},"l");
 var sb=btn(isNew?"Add item":"Save",function(){sb.disabled=true;act("save",{item:collect()},true).then(function(r){sb.disabled=false;if(!r.ok)say(r.error,"bad");else{dlg.close();toast(isNew?"Added":"Saved")}})},"pri");
 fill(dlg,h("div",{cls:"dh"},isNew?"Add an item":"Edit "+src.Name),h("div",{cls:"db"},nm,tf,body,alertBox,out),h("div",{cls:"df"},tb,btn("Cancel",function(){dlg.close()}),sb));
 dlg.showModal();nm.querySelector("input").focus()}

/* ---- log ---- */
var lines=[];
function log(){get("/api/log").then(function(r){lines=arr(r.lines);dlog()}).catch(function(){})}
function sev(l){return/RECOVERED/.test(l)?"Good":/\bDOWN\b|FAILED|EXPIRED|CRITICAL|OVERDUE|[Ee]rror/.test(l)?"Bad":/back online|sent|installed/.test(l)?"Good":/WARNING|holding off|Maintenance/.test(l)?"Warn":""}
function dlog(){var f=$("lfilter").value.trim().toLowerCase(),p=$("lprob").checked,b=$("log"),t=b.scrollTop;fill(b,lines.filter(function(l){var s=sev(l);return(!f||l.toLowerCase().indexOf(f)>=0)&&(!p||s==="Bad"||s==="Warn")}).map(function(l){return h("div",{cls:sev(l)},l)}));b.scrollTop=$("lfollow").checked?b.scrollHeight:t}
$("lfilter").addEventListener("input",dlog);$("lprob").addEventListener("change",dlog);$("lfollow").addEventListener("change",dlog);
$("lcopy").onclick=function(){navigator.clipboard.writeText($("log").innerText).then(function(){toast("Copied")},function(){toast("Your browser blocked copying.",true)})};

/* ---- settings ---- */
function settings(){get("/api/config").then(function(c){if(!c.ok)throw new Error(c.error);cfg=c;var g=c.general,e=c.email,G={},E={},st=h("span",{"aria-live":"polite"}),p=$("p-set");
 var gf=function(f){return field(f,g[f[0]],G)},ef=function(f){return field(f,e[f[0]],E,e.HasPassword)};
 function val(o){var r={};Object.keys(o).forEach(function(k){var v=o[k]();if(v!==null)r[k]=v});return r}
 function save(){st.textContent="Saving...";return act("settings",{general:val(G),email:val(E)},true).then(function(r){st.textContent=r.ok?"Saved.":r.error;st.style.color=r.ok?"":"var(--down)";if(r.ok&&r.webChanged)moved(r.url);return r})}
 function moved(u){var w=G.WebEnabled&&!G.WebEnabled();fill(dlg,h("div",{cls:"dh"},"Web page settings changed"),h("div",{cls:"db"},w?"The web page is now switched off. Turn it back on from the Watchdog window on the server.":["The web page is restarting. If this page stops responding, open ",h("a",{href:u},u)," instead."]),h("div",{cls:"df"},btn("OK",function(){dlg.close()},"pri")));dlg.showModal()}
 var tr=h("div",{"aria-live":"polite"});
 function mail(){save().then(function(r){if(!r.ok)return;fill(tr,h("div",{cls:"msg"},"Sending..."));act("testemail",{},true).then(function(r){if(!r.ok){fill(tr,h("div",{cls:"msg bad"},r.error));return}var n=0;(function again(){act("testresult",{},true).then(function(x){if(x.done)fill(tr,h("div",{cls:"msg "+(x.sent?"ok":"bad")},x.sent?"Sent. Check the inbox.":"It failed: "+x.error));else if(++n<90)setTimeout(again,2000);else fill(tr,h("div",{cls:"msg bad"},"No answer from the mail server yet. See the log."))})})()})})}
 var file=h("input",{type:"file",accept:".json",hidden:true,on:{change:function(){var f=file.files[0];if(!f)return;f.text().then(function(t){file.value="";ask("Import "+f.name+"?","This replaces all items, email and alert settings here. Passwords are not in the file, so you will need to enter them again. A backup of the current settings is kept.","Import",function(){act("import",{json:t}).then(function(r){if(r.ok){toast("Imported "+r.count+" items");settings()}})})})}}});
 fill(p,h("div",{cls:"sec"},h("h3",{},"Email"),ef(["SmtpServer","Mail server","text"]),ef(["SmtpPort","Port","num",0,"","",1,65535]),ef(["UseSSL","Use SSL/TLS","ck"]),ef(["Username","Username","text"]),ef(["Password","Password","pw","","Office 365 and Gmail need an app password, not your normal one."]),
   ef(["From","Send from","text","","Leave blank to use the username."]),ef(["To","Send to","text","","Separate several addresses with a semicolon."]),ef(["SubjectPrefix","Extra subject tag","text"]),btn("Save and send a test email",mail),tr),
  h("div",{cls:"sec"},h("h3",{},"Alerting"),gf(["StartupGraceMinutes","Quiet time after a reboot (minutes)","num",0,"Alerts and auto-restarts wait while the server starts up.","",0,120]),gf(["AlertBatchWindowSec","Group alerts within (seconds)","num",0,"One email instead of several when things fail together. 0 sends each straight away.","",0,600]),
   gf(["RestartNotifyMode","Tell me when this server restarts","sel","","",[["Off","Never"],["UnexpectedOnly","Only unexpected restarts"],["All","Every restart"]]]),gf(["DailyHeartbeat","Send a daily summary email","ck",0,"Also proves Watchdog itself is still running."]),gf(["HeartbeatHour","Summary at (hour, 0 to 23)","num",0,"","",0,23])),
  h("div",{cls:"sec"},h("h3",{},"This server"),gf(["InstanceName","Name in alert emails","text","","Leave blank to use "+c.computer+"."]),gf(["SchedulerResolutionSec","Look for due checks every (seconds)","num",0,"","",1,60]),gf(["ExperimentalFeaturesEnabled","Show VM Service and VM Process monitor types","ck",0,"These look inside a Hyper-V guest and need its login."]),
   h("div",{cls:"sub"},"Startup task: "+(c.bootTask==="Absent"?"not installed. Install it from the Watchdog window so monitoring starts with the server.":c.bootTask.toLowerCase())+" | Settings folder: "+c.configDir)),
  h("div",{cls:"sec"},h("h3",{},"Web page"),h("div",{cls:"sub",style:"margin-bottom:12px"},c.webStatus),gf(["WebEnabled","Web page on","ck",0,"If you turn this off, only the Watchdog window can turn it back on."]),gf(["WebAllowRemote","Allow other computers to open it","ck",0,"Also opens the port in Windows Firewall."]),gf(["WebPort","Port","num",0,"","",1024,65535]),
   gf(["WebAdminGroup","Extra group with full control","text","","DOMAIN\\Group. Administrators of this server always have full control."]),gf(["WebViewerGroup","Group that can only look","text","","DOMAIN\\Group"]),gf(["WebCertThumbprint","Certificate thumbprint","text","","Leave blank for a self-signed one. Use your own to get rid of the browser warning."])),
  h("div",{cls:"sec"},h("h3",{},"Move or back up settings"),h("div",{cls:"sub",style:"margin-bottom:10px"},"Passwords are never included in an export."),btn("Export",function(){get("/api/export").then(function(r){if(!r.ok)throw new Error(r.error);var a=h("a",{href:URL.createObjectURL(new Blob([r.json],{type:"application/json"})),download:"Watchdog-config-"+S.machine+".json"});document.body.appendChild(a);a.click();a.remove()}).catch(function(e){toast(e.message,true)})})," ",btn("Import",function(){file.click()}),file),
  h("div",{cls:"save"},btn("Save settings",save,"pri"),st))}).catch(function(e){fill($("p-set"),h("div",{cls:"msg bad"},e.message))})}

/* ---- navigation ---- */
function go(t){tab=t;["dash","hist","log","set"].forEach(function(x){$("p-"+x).hidden=x!==t});nav();hide();if(t==="log")log();if(t==="set")settings();if(S)draw()}
function nav(){fill($("nav"),[["dash","Dashboard"],["hist","Outages"],["log","Log"],["set","Settings"]].filter(function(x){return x[0]!=="set"||admin()}).map(function(x){return h("button",{type:"button",role:"tab","aria-selected":String(tab===x[0]),on:{click:function(){go(x[0])}}},x[1])}))}
document.addEventListener("keydown",function(e){if(dlg.open)return;if(e.key==="Escape"){closeMenus();hide()}var t=e.target.tagName;if(e.ctrlKey||e.metaKey||e.altKey||t==="INPUT"||t==="SELECT")return;if(e.key==="/"){e.preventDefault();go("dash");$("filter").focus()}if(e.key==="n"&&admin()){e.preventDefault();edit(null)}});
function theme(t){document.documentElement.setAttribute("data-theme",t);$("theme").textContent=t==="dark"?"Light":"Dark"}
var th;try{th=localStorage.getItem("wd-theme")}catch(e){}theme(th||(matchMedia("(prefers-color-scheme: dark)").matches?"dark":"light"));
$("theme").onclick=function(){var t=document.documentElement.getAttribute("data-theme")==="dark"?"light":"dark";theme(t);try{localStorage.setItem("wd-theme",t)}catch(e){}};
nav();poll().then(function(){nav()});
})();
</script>
</body>
</html>
'@


# ==================================================================
#  The engine step - one pass of everything, shared by the window and the headless task
# ==================================================================
$script:NextDueScan = [datetime]::MinValue; $script:NextFileScan = [datetime]::MinValue; $script:NextTakeover = (Get-Date).AddSeconds(60)

function Invoke-Guarded { param([string]$What, [scriptblock]$Do)
    try { & $Do } catch { Write-Log "$What error: $($_.Exception.Message)" }
}

function Sync-FilesFromDisk {
    $stamp = Get-FileStamp $script:ConfigPath
    if ($stamp -and $stamp -ne $script:ConfigStamp) {
        $script:ConfigStamp = $stamp
        if (Reload-AppConfig) { Request-WebRestartIfChanged; Refresh-SettingsUI; Update-TimerInterval }
    }
    if ($script:IsPrimaryInstance) {
        # Requests from a window that is only viewing (it can't run checks itself).
        if ([System.IO.Directory]::Exists($script:CommandDir)) {
            foreach ($f in [System.IO.Directory]::GetFiles($script:CommandDir, "*.json")) {
                try { $c = [System.IO.File]::ReadAllText($f) | ConvertFrom-Json; [System.IO.File]::Delete($f); [void](Invoke-WebOperation -Op "$($c.op)" -Body $c.body -User "$($c.user)" -Cmd $null) }
                catch { Write-Log "A request from another window failed: $($_.Exception.Message)"; try { [System.IO.File]::Delete($f) } catch { } }
            }
        }
    } else {
        $s = Get-FileStamp $script:StatePath;   if ($s -and $s -ne $script:StateStamp)   { Import-RuntimeState }
        $h = Get-FileStamp $script:HistoryPath; if ($h -and $h -ne $script:HistoryStamp) { Import-History }
    }
}

# Viewer window -> monitoring instance. The folder is only writable by administrators.
function Send-ViewerCommand { param([string]$Op, $Body = $null)
    try {
        if (-not (Test-Path $script:CommandDir)) { New-Item -ItemType Directory -Path $script:CommandDir -Force | Out-Null }
        $id = [guid]::NewGuid().ToString('N'); $tmp = Join-Path $script:CommandDir "$id.tmp"
        [System.IO.File]::WriteAllText($tmp, ([ordered]@{ op=$Op; body=$Body; user="$env:USERDOMAIN\$env:USERNAME" } | ConvertTo-Json -Depth 4 -Compress))
        [System.IO.File]::Move($tmp, (Join-Path $script:CommandDir "$id.json"))
    } catch { Write-Log "Could not reach the background instance: $($_.Exception.Message)" }
}

# If the monitoring instance has died, a window that is still open takes over rather than
# sitting there showing old results.
function Test-Takeover {
    if ($script:IsPrimaryInstance -or (Get-Date) -lt $script:NextTakeover) { return }
    $script:NextTakeover = (Get-Date).AddSeconds(30)
    $s = Get-FileStamp $script:StatePath
    if ($s -and ([datetime]::UtcNow - $s).TotalSeconds -lt 150) { return }
    if (Test-AcquireMonitorLock) {
        $script:IsPaused = $false
        Write-Log "The background instance has stopped - this window is now doing the monitoring."
        Set-ViewerControls; Request-WebRestart; $script:UiDirty = $true
    }
}

function Invoke-EngineStep {
    $now = Get-Date
    if ($now -ge $script:NextFileScan) { $script:NextFileScan = $now.AddSeconds(2); Invoke-Guarded "File sync" { Sync-FilesFromDisk }; Invoke-Guarded "Takeover" { Test-Takeover } }
    Invoke-Guarded "Send-completion" { Complete-PendingSends }
    if (-not $script:IsPrimaryInstance) { return }

    Invoke-Guarded "Web" { Update-WebServer; Invoke-WebCommands }
    if (-not $script:IsPaused -and $now -ge $script:NextDueScan) {
        $script:NextDueScan = $now.AddSeconds([Math]::Max(1,[int]$script:General.SchedulerResolutionSec))
        if ($script:MaintenanceUntil -and $now -ge $script:MaintenanceUntil) { $script:MaintenanceUntil = $null; $script:MaintenanceBy = ""; $script:StateDirty = $true; $script:UiDirty = $true; Write-Log "Maintenance mode ended - alerts are back on." }
        Invoke-Guarded "Scheduler" { Start-DueChecks }
        Invoke-Guarded "Restart-notice" { Check-RestartNotice }
        Invoke-Guarded "Heartbeat" { Check-Heartbeat }
    }
    Invoke-Guarded "Check" { Receive-PoolJobs }
    Invoke-Guarded "Batch flush" { Flush-AlertBatchIfDue }
    Invoke-Guarded "Email retry" { Send-DueRetries }
    Invoke-Guarded "State" { Save-RuntimeState }
    Invoke-Guarded "Web status" { Publish-WebSnapshot }
}

function Request-CheckAll {
    if (-not $script:IsPrimaryInstance) { Send-ViewerCommand -Op 'checkall'; return }
    foreach ($it in $script:Items) { Ensure-ItemState -Item $it; $script:ItemState[$it.Id].NextCheckTime = Get-Date }
    $script:NextDueScan = [datetime]::MinValue
}

function Update-TimerInterval { $script:NextDueScan = [datetime]::MinValue }

# WinForms timer. An exception that escapes here would end the whole app, so nothing may.
function Invoke-SchedulerTick {
    try {
        Invoke-EngineStep
        if ($script:UiDirty -and $script:UI.Form -and $script:UI.Form.Visible) { Update-Dashboard; $script:UiDirty = $false }
        elseif ($script:UiDirty) { Update-TrayStatus }
    } catch { try { Write-Log "Dashboard error: $($_.Exception.Message)" } catch { } }
}

function Invoke-CheckAllNow {
    Request-CheckAll
    if ($script:UI.StatusBar) { $script:UI.StatusBar.Text = "Checking everything..." }
    Invoke-SchedulerTick
}

# ---- Daily heartbeat: one "still alive / status summary" email per day ----
$script:LastHeartbeatDate = $null
$script:LastHeartbeatAttempt = $null
function Check-Heartbeat {
    if (-not $script:General.DailyHeartbeat) { return }
    $now = Get-Date
    if ("$($script:LastHeartbeatDate)" -eq $now.ToString('yyyy-MM-dd')) { return }     # saved to disk, so a restart can't send it twice
    # Send at the chosen hour, or up to 6 hours late if the server was off or mail was down.
    $late = $now.Hour - [int]$script:General.HeartbeatHour
    if ($late -lt 0 -or $late -gt 6) { return }
    foreach ($e in $script:PendingSends) { if ($e.Kind -eq 'Heartbeat') { return } }

    # Don't hammer the mail server retrying every scheduler tick if it keeps failing -
    # try at most once every 5 minutes while we're still inside the target hour.
    if ($script:LastHeartbeatAttempt -and ((Get-Date) - $script:LastHeartbeatAttempt).TotalMinutes -lt 5) { return }
    $script:LastHeartbeatAttempt = Get-Date

    # @(...) matters: a single match is one hashtable, and ITS Count is its number of fields.
    $down = @($script:ItemState.Values | Where-Object { $_.LastStatus -eq "Down" }).Count
    $warn = @($script:ItemState.Values | Where-Object { $_.LastStatus -eq "Warning" }).Count
    $head = if ($down -gt 0) { "$down DOWN, $warn warning" } elseif ($warn -gt 0) { "$warn warning" } else { "all healthy" }

    # Send is async now - Complete-PendingSends marks today as "done" (Kind='Heartbeat')
    # only once the send genuinely succeeds, so a failure still retries within the hour.
    Send-AlertEmail -Status "DAILY" -ItemName $head -BodyHtmlOverride (Build-HeartbeatTableHtml) -Kind 'Heartbeat'
}

# ==================================================================
#  Headless engine (no GUI) - launched by the boot Scheduled Task
# ==================================================================
function Start-HeadlessLoop {
    $script:General.ShowBalloonTips = $false   # no tray in headless
    Write-Log "Watchdog v$($script:AppVersion) started HEADLESS (no GUI) - watching $($script:Items.Count) item(s)."
    while ($true) {
        try { Invoke-EngineStep; $script:UiDirty = $false } catch { try { Write-Log "Engine error: $($_.Exception.Message)" } catch { } }
        # Sleep until something can happen: quickly while work is in flight, otherwise up to
        # a second. A web request sets the event and wakes the loop straight away.
        $ms = if ($script:PoolJobs.Count -gt 0 -or $script:PendingSends.Count -gt 0) { 200 } else { 1000 }
        [void]$script:Web.Wake.WaitOne($ms)
    }
}

# A real function (not a local scriptblock) so it resolves correctly no matter which
# button/menu callback invokes it later - unlike a local variable, function name lookup
# doesn't depend on which scope happened to define it.
function Set-SelectedItemsEnabled { param([bool]$NewEnabled)
    if (-not $script:UI.ItemList -or $script:UI.ItemList.SelectedItems.Count -eq 0) { return }
    $ids = @($script:UI.ItemList.SelectedItems | ForEach-Object { $_.Tag })
    $changed = 0
    for ($i=0; $i -lt $script:Items.Count; $i++) {
        if ($script:Items[$i].Id -in $ids -and $script:Items[$i].Enabled -ne $NewEnabled) {
            Ensure-ItemState -Item $script:Items[$i]; $script:ItemState[$script:Items[$i].Id].NextCheckTime = Get-Date
            $script:Items[$i].Enabled = $NewEnabled; $changed++
        }
    }
    if ($changed -gt 0) {
        $script:NextDueScan = [datetime]::MinValue
        Write-Log "$(if ($NewEnabled) {'Enabled'} else {'Disabled'}) $changed item(s)."
        [void](Save-AppConfig); Update-Dashboard
    }
}

# Tray icon, header pill and footer. Separate from the table so it stays right while the
# window is hidden, without rebuilding a list nobody can see.
function Update-TrayStatus {
    if (-not $script:UI.Tray) { return }
    $up=0;$down=0;$warn=0;$dis=0
    foreach ($it in $script:Items) {
        Ensure-ItemState -Item $it
        $s = if (-not $it.Enabled) { "Disabled" } else { $script:ItemState[$it.Id].LastStatus }
        switch ($s) { "Up"{$up++} "Down"{$down++} "Warning"{$warn++} "Disabled"{$dis++} }
    }
    if ($script:Items.Count -eq 0)      { $color="Gray";  $txt="Nothing monitored yet" }
    elseif ($script:IsPaused)           { $color="Gray";  $txt="Paused" }
    elseif ($down -gt 0)                { $color="Red";   $txt="$down down" }
    elseif ($warn -gt 0)                { $color="Amber"; $txt="$warn warning" }
    elseif ($up -eq 0)                  { $color="Gray";  $txt=$(if ($dis -eq $script:Items.Count) { "All disabled" } else { "Checking..." }) }
    else                                { $color="Green"; $txt="All healthy" }
    if (Test-InMaintenance) { $txt = "Maintenance - $txt" }
    $script:UI.Tray.Icon = $script:Icons[$color]
    $t = "Watchdog - $txt"; $script:UI.Tray.Text = $t.Substring(0, [Math]::Min(63, $t.Length))   # Windows allows 63 characters
    $script:UI.Pill.Text = $txt; $script:UI.Pill.BackColor = $script:Theme[$color]
    $script:UI.LblUp.Text = "$up"; $script:UI.LblWarn.Text = "$warn"; $script:UI.LblDown.Text = "$down"; $script:UI.LblDis.Text = "$dis"
    if ($script:UI.MenuMaint) { $script:UI.MenuMaint.Text = if (Test-InMaintenance) { "End maintenance mode" } else { "Maintenance mode for 1 hour" } }
    if ($script:UI.LblWebStatus) { $script:UI.LblWebStatus.Text = "Status: $($script:WebStatus)" }

    $last = $null
    foreach ($st in $script:ItemState.Values) { if ($st.LastChecked -and (-not $last -or $st.LastChecked -gt $last)) { $last = $st.LastChecked } }
    if ($last) { $script:UI.LblLastCheck.Text = $last.ToString("HH:mm:ss") }
    $foot = if (Test-InMaintenance) { "Maintenance mode until $($script:MaintenanceUntil.ToString('ddd HH:mm')) - alerts are held" }
            elseif ($script:LastEmail -and -not $script:LastEmail.Ok) { "Last email FAILED: $($script:LastEmail.Error)" }
            elseif (-not $script:IsPrimaryInstance) { "Live view - the background task is doing the monitoring" }
            else { "" }
    if ($foot) { $script:UI.StatusBar.Text = $foot } elseif ($last) { $script:UI.StatusBar.Text = "Last check: $($last.ToString('HH:mm:ss'))" }
}

function Update-Dashboard {
    $lv = $script:UI.ItemList
    if (-not $lv) { return }
    Update-TrayStatus
    $filterText = if ($script:UI.TxtFilter) { $script:UI.TxtFilter.Text.Trim() } else { "" }

    $rows = New-Object System.Collections.ArrayList
    foreach ($it in $script:Items) {
        Ensure-ItemState -Item $it
        $st = $script:ItemState[$it.Id]
        $status = if (-not $it.Enabled) { "Disabled" } else { "$($st.LastStatus)" }
        # A row briefly highlights the one time its status changes, then goes back to normal.
        $changed = ($null -ne $st.LastRenderedStatus) -and ($st.LastRenderedStatus -ne $status)
        $st.LastRenderedStatus = $status
        $target = Get-TargetLabel $it
        if ($filterText -and ("$($it.Name) $target $status $($st.LastMessage)").IndexOf($filterText, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $typeLabel = switch($it.Type){"Port"{"TCP Port"}"Url"{"HTTP(S)"}"Cert"{"TLS Cert"}"VMService"{"VM Svc"}"VMProcess"{"VM Proc"}"VMState"{"VM State"}"BackupDrive"{"Backup"}default{$it.Type}}
        $pct = Get-HistoryPercent -Id $it.Id -Days 30
        $detail = if ($st.SnoozeUntil -and (Get-Date) -lt $st.SnoozeUntil) { "[snoozed] $($st.LastMessage)" } else { "$($st.LastMessage)" }
        [void]$rows.Add([PSCustomObject]@{
            Id=$it.Id; Status=$status; Changed=$changed; Interval=[int]$it.CheckIntervalSec
            Rank=$(switch ($status) { "Down"{0} "Warning"{1} "Unknown"{2} "Up"{3} default{4} }); Pct=$(if ($null -ne $pct) { $pct } else { -1 })
            Ms=$(if ($null -ne $st.LastResponseMs) { [int]$st.LastResponseMs } else { -1 })
            Last=$(if ($st.LastChecked) { $st.LastChecked } else { [datetime]::MinValue }); Next=$(if ($st.NextCheckTime) { $st.NextCheckTime } else { [datetime]::MaxValue })
            Cells=[string[]]@("$($it.Name)", "$typeLabel", "$target", "$($it.CheckIntervalSec)s", $status, $(if ($null -ne $pct) { "$pct%" } else { "-" }),
                $(if ($null -ne $st.LastResponseMs) { "$($st.LastResponseMs) ms" } else { "-" }), "$detail",
                $(if ($st.LastChecked) { $st.LastChecked.ToString("HH:mm:ss") } else { "-" }), $(if ($it.Enabled -and $st.NextCheckTime) { $st.NextCheckTime.ToString("HH:mm:ss") } else { "-" }))
        })
    }
    $key = switch ([int]$script:UI.SortColumn) {
        1 { { $_.Cells[1] } } 2 { { $_.Cells[2] } } 3 { { $_.Interval } } 4 { { $_.Rank } } 5 { { $_.Pct } } 6 { { $_.Ms } } 7 { { $_.Cells[7] } } 8 { { $_.Last } } 9 { { $_.Next } } default { { $_.Cells[0] } }
    }
    $sorted = @($rows | Sort-Object -Property @{ Expression=$key; Descending=(-not $script:UI.SortAscending) }, @{ Expression={ $_.Cells[0] } })

    # Normally only a few cells differ from last time. Change just those; rebuilding every
    # row every few seconds is what made the list flicker and lose its scroll position.
    $same = $lv.Items.Count -eq $sorted.Count
    if ($same) { for ($i = 0; $i -lt $sorted.Count; $i++) { if ($lv.Items[$i].Tag -ne $sorted[$i].Id) { $same = $false; break } } }
    $selected = if ($same) { @() } else { @($lv.SelectedItems | ForEach-Object { $_.Tag }) }
    $lv.BeginUpdate()
    try {
        if (-not $same) { $lv.Items.Clear() }
        for ($i = 0; $i -lt $sorted.Count; $i++) {
            $r = $sorted[$i]
            if ($same) {
                $row = $lv.Items[$i]
                for ($c = 0; $c -lt $r.Cells.Length; $c++) { if ($row.SubItems[$c].Text -cne $r.Cells[$c]) { $row.SubItems[$c].Text = $r.Cells[$c] } }
            } else { $row = New-Object System.Windows.Forms.ListViewItem(,$r.Cells); $row.Tag = $r.Id }
            $back = [System.Drawing.Color]::White
            if ($r.Changed) { switch ($r.Status) { "Down"{$back=[System.Drawing.Color]::FromArgb(255,224,224)} "Up"{$back=[System.Drawing.Color]::FromArgb(224,255,224)} "Warning"{$back=[System.Drawing.Color]::FromArgb(255,244,205)} } }
            if ($row.BackColor.ToArgb() -ne $back.ToArgb()) { $row.BackColor = $back }
            if (-not $same) { if ($r.Id -in $selected) { $row.Selected = $true }; [void]$lv.Items.Add($row) }
        }
    } finally { $lv.EndUpdate() }

    $hasAny = $script:Items.Count -gt 0
    if ($script:UI.ItemListEmpty -and $lv.Visible -ne $hasAny) { $lv.Visible = $hasAny; $script:UI.ItemListEmpty.Visible = -not $hasAny }
}

# Which menu items make sense depends on whether this window is doing the monitoring.
function Set-ViewerControls {
    if ($script:UI.MenuPause) { $script:UI.MenuPause.Enabled = $script:IsPrimaryInstance }
}

# Hands monitoring to the background task that was just installed, without a restart.
function Switch-ToViewer {
    if (-not $script:IsPrimaryInstance) { return }
    Save-RuntimeState -Force
    Stop-WebServer
    try { $script:MonitorMutex.ReleaseMutex() } catch { }
    $script:IsPrimaryInstance = $false; $script:NextTakeover = (Get-Date).AddSeconds(90)
    Write-Log "Monitoring handed over to the background task - this window is now a live view."
    Set-ViewerControls; $script:UiDirty = $true
}

function Update-BootStatus {
    if (-not $script:UI.LblBoot) { return }
    $state = Get-BootTaskState
    if ($state -eq "Absent") {
        $script:UI.LblBoot.Text = "Status: not installed"; $script:UI.LblBoot.ForeColor = $script:Theme.Gray
    } elseif ($state -eq "Running") {
        $script:UI.LblBoot.Text = "Status: installed (running)"; $script:UI.LblBoot.ForeColor = $script:Theme.Green
    } else {
        $script:UI.LblBoot.Text = "Status: installed ($state)"; $script:UI.LblBoot.ForeColor = $script:Theme.Amber
    }
}

# Builds the Help tab's content directly into the RichTextBox. Kept in one place so it's
# easy to keep in sync as features change - this is the in-app equivalent of README.txt.
function Populate-HelpText { param($Box)
    $normalFont = New-Object System.Drawing.Font($script:BaseFont.FontFamily, 9)
    $headerFont = New-Object System.Drawing.Font($script:BaseFont.FontFamily, 13, [System.Drawing.FontStyle]::Bold)
    $subFont    = New-Object System.Drawing.Font($script:BaseFont.FontFamily, 10, [System.Drawing.FontStyle]::Bold)
    $darkColor  = [System.Drawing.Color]::FromArgb(33,37,43)
    $bodyColor  = [System.Drawing.Color]::FromArgb(55,55,55)

    function local:AddHeader([string]$text) {
        $Box.SelectionStart = $Box.TextLength; $Box.SelectionLength = 0
        $Box.SelectionFont = $headerFont; $Box.SelectionColor = $darkColor
        $Box.AppendText("$text`n")
    }
    function local:AddSub([string]$text) {
        $Box.SelectionStart = $Box.TextLength; $Box.SelectionLength = 0
        $Box.SelectionFont = $subFont; $Box.SelectionColor = $darkColor
        $Box.AppendText("$text`n")
    }
    function local:AddBody([string]$text) {
        $Box.SelectionStart = $Box.TextLength; $Box.SelectionLength = 0
        $Box.SelectionFont = $normalFont; $Box.SelectionColor = $bodyColor
        $Box.AppendText("$text`n")
    }
    function local:AddSpace { $Box.AppendText("`n") }

    AddHeader "Watchdog - Quick Help"
    AddBody "Watchdog monitors services, processes, ports, websites, certificates, Hyper-V VMs, and rotating backup drives, and emails you when something needs attention."
    AddSpace

    AddSub "Monitor Types"
    AddBody "- Windows Service / Process / TCP Port / HTTP(S) URL - the basics. Fast, cheap checks, every 30-60 seconds by default."
    AddBody "- Ping / Disk Space - is a device on the network, and is a drive filling up (warning and critical levels)."
    AddBody "- TLS Certificate - watches expiry date. Warns well ahead of time (60 days by default); alerts immediately if it's actually expired."
    AddBody "- VM State (Hyper-V) - is the VM powered on? Can auto-start it if found off. No guest credentials needed."
    AddBody "- VM Service / VM Process (Hyper-V) - checks something INSIDE a guest VM over PowerShell Direct. Hidden by default - turn on under General tab > Experimental Settings."
    AddBody "- Backup Drive Rotation - tracks days since a rotating USB backup drive was last swapped. Auto-detects disconnect/reconnect (or even a same-letter drive swap missed between checks)."
    AddSpace

    AddSub "How Alerting Works"
    AddBody "Each item has its own check interval, a 'consecutive failures before emailing' threshold (so a single blip doesn't trigger an alert), and a re-notify interval (0 = notify once and stay quiet until it's fixed)."
    AddBody "Recovery emails tell you when something's back up - including how long it was actually down for. If auto-restart fixes something fast enough that it never crossed the alert threshold, you still get told (marked as an auto-heal), rather than silence."
    AddBody "Emails are colour-coded per situation (red = Down/Critical/Expired, amber = Warning/Expiring/Overdue, green = Up/Renewed/Rotated) with the item's name and status in the subject line, and the machine name in the sender - so the important part is visible even on a phone's truncated notification."
    AddBody "'Alert batching window' (General tab, off by default) groups multiple Down/Warning alerts that happen within a short window into one combined email instead of a flood of separate ones - useful if one root cause (e.g. the host losing network) takes out several things at once. It only delays the notification, never the auto-restart action itself."
    AddSpace

    AddSub "Starting Watchdog Automatically (General tab)"
    AddBody "- 'Run at my Windows login' - starts with the tray icon visible whenever you log in."
    AddBody "- 'Install Startup Task' - runs headless (no window) as SYSTEM at every Windows boot, before anyone logs in. No password needed, and unaffected if your account password ever changes."
    AddBody "- 'Startup grace period' (default 10 min) - holds off on alert emails and auto-restarts for this long after a genuine reboot, so a VM or app that's simply still starting up isn't mistaken for an outage. Checks and the dashboard still work normally during this window."
    AddSpace

    AddSub "Only One Instance Ever Sends Alerts"
    AddBody "If you open this window while the Startup Task is already running in the background, this window becomes a live view of it. You can still view and edit everything and use Check now, but checks and emails come from the background instance, so you never get duplicate alerts. Changes are picked up within a few seconds."
    AddSpace

    AddSub "Web Page (General tab)"
    AddBody "The same dashboard, item editor, log and settings in a browser. It answers only on this machine until you tick 'Allow other computers'. Sign in with a Windows account that is an administrator on this server, or in a group you add. The browser shows a certificate warning because the certificate is self-signed; that is expected."
    AddSpace

    AddSub "Maintenance Mode"
    AddBody "Use it before planned work (tray menu or web page). Checks carry on, but alerts and auto-restarts are held until it ends. Single items can be snoozed from the web page."
    AddSpace

    AddSub "Where Things Live"
    AddBody "Config file: $($script:ConfigDir)\config.json (auto-backed up to a 'backups' subfolder on every Save)"
    AddBody "Log file: $($script:LogPath) (auto-rotates once it passes 5MB)"
    AddSpace

    AddSub "Troubleshooting"
    AddBody "- Test Email failing: this is almost always Outlook/Gmail requiring an 'app password' instead of your normal login password once two-step verification is on."
    AddBody "- Startup Task not showing in Task Scheduler: press F5 to refresh - it doesn't auto-update, and the task sits at the top level of the library."
    AddBody "- Hyper-V VM Service/Process checks failing: the VM must be running, and the guest username/password must be a real account INSIDE that VM, not on the host."
    AddBody "- For anything else: the Log tab records the exact reason behind a failure in plain English - that's always the first place to look."

    $Box.SelectionStart = 0
}

# Pull the Email tab fields into $script:Email. A function (not a local scriptblock)
# so it stays callable from button handlers after the window is built.
function Apply-EmailFromUI {
    $script:Email.SmtpServer=$script:UI.TxtSmtp.Text.Trim(); $script:Email.SmtpPort=[int]$script:UI.NumPort.Value
    $script:Email.UseSSL=$script:UI.ChkSsl.Checked; $script:Email.Username=$script:UI.TxtUser.Text.Trim()
    if ($script:UI.TxtPass.Tag -ne "unchanged") { $script:Email.EncryptedPassword = Protect-PlainPassword $script:UI.TxtPass.Text }
    $script:Email.From=$script:UI.TxtFrom.Text.Trim(); $script:Email.To=$script:UI.TxtTo.Text.Trim(); $script:Email.SubjectPrefix=$script:UI.TxtPrefix.Text.Trim()
}

# Push current $script:Email / $script:General into the tab controls (used after Import).
function Refresh-SettingsUI {
    if (-not $script:UI.TxtSmtp) { return }
    $script:UI.TxtSmtp.Text=$script:Email.SmtpServer; $script:UI.NumPort.Value=[Math]::Min(65535,[Math]::Max(1,[int]$script:Email.SmtpPort))
    $script:UI.ChkSsl.Checked=[bool]$script:Email.UseSSL; $script:UI.TxtUser.Text=$script:Email.Username
    $script:UI.TxtFrom.Text=$script:Email.From; $script:UI.TxtTo.Text=$script:Email.To; $script:UI.TxtPrefix.Text=$script:Email.SubjectPrefix
    if (-not [string]::IsNullOrWhiteSpace($script:Email.EncryptedPassword)) { $script:UI.TxtPass.Text="********"; $script:UI.TxtPass.Tag="unchanged" } else { $script:UI.TxtPass.Text=""; $script:UI.TxtPass.Tag=$null }
    $script:UI.NumRes.Value=[Math]::Min(60,[Math]::Max(1,[int]$script:General.SchedulerResolutionSec))
    $script:UI.ChkBalloon.Checked=[bool]$script:General.ShowBalloonTips; $script:UI.ChkMin.Checked=[bool]$script:General.MinimizeToTrayOnClose
    $script:UI.ChkStartMin.Checked=[bool]$script:General.StartMinimized; $script:UI.ChkStartup.Checked=[bool]$script:General.RunAtStartup
    $script:UI.ChkHb.Checked=[bool]$script:General.DailyHeartbeat; $script:UI.NumHb.Value=[Math]::Min(23,[Math]::Max(0,[int]$script:General.HeartbeatHour))
    if ($script:UI.TxtInstance) { $script:UI.TxtInstance.Text=$script:General.InstanceName }
    if ($script:UI.ChkWeb) {
        $script:UI.ChkWeb.Checked=[bool]$script:General.WebEnabled; $script:UI.ChkWebRemote.Checked=[bool]$script:General.WebAllowRemote
        $script:UI.NumWebPort.Value=[Math]::Min(65535,[Math]::Max(1024,[int]$script:General.WebPort))
        $script:UI.TxtWebAdmin.Text="$($script:General.WebAdminGroup)"; $script:UI.TxtWebView.Text="$($script:General.WebViewerGroup)"
    }
    if ($script:UI.NumGrace) { $script:UI.NumGrace.Value=[Math]::Min(120,[Math]::Max(0,[int]$script:General.StartupGraceMinutes)) }
    if ($script:UI.NumBatch) { $script:UI.NumBatch.Value=[Math]::Min(600,[Math]::Max(0,[int]$script:General.AlertBatchWindowSec)) }
    if ($script:UI.ChkExperimental) { $script:UI.ChkExperimental.Checked=[bool]$script:General.ExperimentalFeaturesEnabled }
    if ($script:UI.CmbRestartNotify) { $script:UI.CmbRestartNotify.SelectedItem = switch ("$($script:General.RestartNotifyMode)") { 'UnexpectedOnly' { "Unexpected outages only" } 'All' { "All restarts" } default { "Off" } } }
}

# ==================================================================
#  Main window
# ==================================================================
function Build-MainWindow {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = "Watchdog"; $form.Size = New-Object System.Drawing.Size(1140, 760)
    $form.StartPosition = "CenterScreen"; $form.MinimumSize = New-Object System.Drawing.Size(900, 600)
    $form.Font = $script:BaseFont; $form.Icon = $script:Icons['Gray']
    $script:UI.Form = $form

    $header = New-Object System.Windows.Forms.Panel; $header.Dock="Top"; $header.Height=60; $header.BackColor=$script:Theme.HeaderBg2

    # Drawn rather than a letter in a box - a letterform inside a small rounded square
    # never sits quite right optically. This is a simple concentric "watching" mark.
    $logoBox = New-Object System.Windows.Forms.Panel; $logoBox.Size=New-Object System.Drawing.Size(30,30); $logoBox.Location=New-Object System.Drawing.Point(16,15); $logoBox.BackColor=$script:Theme.HeaderBg2
    $logoBox.Add_Paint({
        param($sender,$e)
        $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $ring = New-Object System.Drawing.Pen($script:Theme.Green, 2.2)
        $e.Graphics.DrawEllipse($ring, 2, 2, 25, 25)
        $ring.Dispose()
        $core = New-Object System.Drawing.SolidBrush($script:Theme.Green)
        $e.Graphics.FillEllipse($core, 10, 10, 9, 9)
        $core.Dispose()
    })

    # Top line reads left to right: logo, name, slogan, version. Widths are generous -
    # "Watchdog" at 14pt semibold was being clipped by a 96px label.
    $title = New-Object System.Windows.Forms.Label; $title.Text="Watchdog"; $title.ForeColor=$script:Theme.HeaderText; $title.Font=$script:HeaderFont
    $title.AutoSize=$false; $title.TextAlign="MiddleLeft"; $title.Size=New-Object System.Drawing.Size(116,24)
    $title.Location=New-Object System.Drawing.Point(54,11)
    $tagline = New-Object System.Windows.Forms.Label; $tagline.Text="Windows monitoring and alerting"; $tagline.ForeColor=$script:Theme.HeaderSubtle; $tagline.Font=$script:BaseFont
    $tagline.AutoSize=$false; $tagline.TextAlign="MiddleLeft"; $tagline.Size=New-Object System.Drawing.Size(200,24)
    $tagline.Location=New-Object System.Drawing.Point(174,18)
    $lblHdrVer = New-Object System.Windows.Forms.Label; $lblHdrVer.Text="v$($script:AppVersion)"; $lblHdrVer.ForeColor=$script:Theme.HeaderSubtle; $lblHdrVer.Font=$script:BaseFont
    $lblHdrVer.AutoSize=$false; $lblHdrVer.TextAlign="MiddleLeft"; $lblHdrVer.Size=New-Object System.Drawing.Size(60,24)
    $lblHdrVer.Location=New-Object System.Drawing.Point(382,18)
    # Machine name sits on its own line under the name.
    $subtitle = New-Object System.Windows.Forms.Label; $subtitle.Text=(Get-InstanceName); $subtitle.ForeColor=$script:Theme.HeaderSubtle; $subtitle.Font=$script:BaseFont
    $subtitle.AutoSize=$false; $subtitle.TextAlign="MiddleLeft"; $subtitle.Size=New-Object System.Drawing.Size(300,18)
    $subtitle.Location=New-Object System.Drawing.Point(55,34)

    # Right-hand side lives in a docked panel so it stays put at any window width -
    # AutoSize labels anchored Right get pushed off the edge instead of repositioning.
    $hdrRight = New-Object System.Windows.Forms.Panel
    $hdrRight.Dock = "Right"; $hdrRight.Width = 330; $hdrRight.BackColor = $script:Theme.HeaderBg2
    $lblLastLbl = New-Object System.Windows.Forms.Label; $lblLastLbl.Text="LAST CHECK"; $lblLastLbl.ForeColor=$script:Theme.HeaderSubtle; $lblLastLbl.Font=$script:MicroFont
    $lblLastLbl.AutoSize=$false; $lblLastLbl.TextAlign="MiddleRight"; $lblLastLbl.Size=New-Object System.Drawing.Size(100,14)
    $lblLastLbl.Location=New-Object System.Drawing.Point(6,16)
    $lblLastVal = New-Object System.Windows.Forms.Label; $lblLastVal.Text="-"; $lblLastVal.ForeColor=[System.Drawing.Color]::FromArgb(229,231,235); $lblLastVal.Font=$script:BaseFont
    $lblLastVal.AutoSize=$false; $lblLastVal.TextAlign="MiddleRight"; $lblLastVal.Size=New-Object System.Drawing.Size(100,18)
    $lblLastVal.Location=New-Object System.Drawing.Point(6,32)

    $pill = New-Object System.Windows.Forms.Label; $pill.Text="  starting  "; $pill.ForeColor=[System.Drawing.Color]::White; $pill.Font=$script:BoldFont
    $pill.BackColor=$script:Theme.Gray; $pill.TextAlign="MiddleCenter"; $pill.AutoSize=$false
    $pill.Size=New-Object System.Drawing.Size(190,28); $pill.Location=New-Object System.Drawing.Point(128,16)
    Set-RoundedRegion -Control $pill -Radius 14
    $hdrRight.Controls.AddRange(@($lblLastLbl,$lblLastVal,$pill))
    $header.Controls.AddRange(@($logoBox,$title,$tagline,$lblHdrVer,$subtitle))
    $header.Controls.Add($hdrRight)
    $script:UI.Pill = $pill; $script:UI.LblLastCheck = $lblLastVal

    $tabs = New-Object System.Windows.Forms.TabControl; $tabs.Dock="Fill"; $tabs.Padding=New-Object System.Drawing.Point(12,6)

    $tabItems = New-Object System.Windows.Forms.TabPage; $tabItems.Text="  Monitored Items  "; $tabItems.BackColor=[System.Drawing.Color]::White

    $summary = New-Object System.Windows.Forms.Panel; $summary.Dock="Top"; $summary.Height=78; $summary.BackColor=$script:Theme.Panel
    $mcUp   = New-MetricCard -X 14  -Y 8 -W 150 -H 60 -Caption "UP"       -AccentColor $script:Theme.Green
    $mcWarn = New-MetricCard -X 172 -Y 8 -W 150 -H 60 -Caption "WARNING"  -AccentColor $script:Theme.Amber
    $mcDown = New-MetricCard -X 330 -Y 8 -W 150 -H 60 -Caption "DOWN"     -AccentColor $script:Theme.Red
    $mcDis  = New-MetricCard -X 488 -Y 8 -W 150 -H 60 -Caption "DISABLED" -AccentColor $script:Theme.Gray
    $lblFilter = New-Object System.Windows.Forms.Label; $lblFilter.Text="Filter:"; $lblFilter.Location=New-Object System.Drawing.Point(4,29); $lblFilter.AutoSize=$true
    $txtFilter = New-Object System.Windows.Forms.TextBox; $txtFilter.Location=New-Object System.Drawing.Point(48,26); $txtFilter.Size=New-Object System.Drawing.Size(180,24)
    # In its own docked panel: anchored directly to a panel that hasn't been sized yet, it
    # ended up past the right-hand edge of the window.
    $filterBox = New-Object System.Windows.Forms.Panel; $filterBox.Dock="Right"; $filterBox.Width=242; $filterBox.BackColor=$script:Theme.Panel
    $filterBox.Controls.AddRange(@($lblFilter,$txtFilter))
    $summary.Controls.AddRange(@($mcUp.Card,$mcWarn.Card,$mcDown.Card,$mcDis.Card)); $summary.Controls.Add($filterBox)
    $script:UI.LblUp=$mcUp.ValueLabel; $script:UI.LblWarn=$mcWarn.ValueLabel; $script:UI.LblDown=$mcDown.ValueLabel; $script:UI.LblDis=$mcDis.ValueLabel; $script:UI.TxtFilter=$txtFilter

    $toolbar = New-Object System.Windows.Forms.Panel; $toolbar.Dock="Bottom"; $toolbar.Height=48
    $btnAdd    = New-Object System.Windows.Forms.Button; $btnAdd.Text="Add...";    $btnAdd.Location=New-Object System.Drawing.Point(10,8);  $btnAdd.Size=New-Object System.Drawing.Size(95,32)
    $btnEdit   = New-Object System.Windows.Forms.Button; $btnEdit.Text="Edit...";  $btnEdit.Location=New-Object System.Drawing.Point(112,8); $btnEdit.Size=New-Object System.Drawing.Size(95,32)
    $btnDup    = New-Object System.Windows.Forms.Button; $btnDup.Text="Duplicate"; $btnDup.Location=New-Object System.Drawing.Point(214,8); $btnDup.Size=New-Object System.Drawing.Size(95,32)
    $btnRemove = New-Object System.Windows.Forms.Button; $btnRemove.Text="Remove"; $btnRemove.Location=New-Object System.Drawing.Point(316,8); $btnRemove.Size=New-Object System.Drawing.Size(95,32)
    $btnCheck  = New-Object System.Windows.Forms.Button; $btnCheck.Text="Check now"; $btnCheck.Location=New-Object System.Drawing.Point(432,8); $btnCheck.Size=New-Object System.Drawing.Size(110,32)
    $btnEnableSel  = New-Object System.Windows.Forms.Button; $btnEnableSel.Text="Enable";  $btnEnableSel.Location=New-Object System.Drawing.Point(560,8); $btnEnableSel.Size=New-Object System.Drawing.Size(80,32)
    $btnDisableSel = New-Object System.Windows.Forms.Button; $btnDisableSel.Text="Disable"; $btnDisableSel.Location=New-Object System.Drawing.Point(645,8); $btnDisableSel.Size=New-Object System.Drawing.Size(80,32)
    Set-FlatButton -Button $btnAdd -Primary
    foreach ($b in @($btnEdit,$btnDup,$btnRemove,$btnCheck,$btnEnableSel,$btnDisableSel)) { Set-FlatButton -Button $b }
    $toolbar.BackColor = [System.Drawing.Color]::White
    $toolbar.Controls.AddRange(@($btnAdd,$btnEdit,$btnDup,$btnRemove,$btnCheck,$btnEnableSel,$btnDisableSel))
    $script:UI.BtnEdit = $btnEdit
    $script:UI.BtnDup = $btnDup
    $script:UI.BtnAdd = $btnAdd; $script:UI.BtnCheck = $btnCheck

    # Right-click menu mirrors the toolbar - selecting the row under the cursor first,
    # since ListView doesn't do that automatically on a right-click.
    $lvMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miEdit = $lvMenu.Items.Add("Edit...")
    $miDup = $lvMenu.Items.Add("Duplicate")
    [void]$lvMenu.Items.Add("-")
    $miEnable = $lvMenu.Items.Add("Enable")
    $miDisable = $lvMenu.Items.Add("Disable")
    [void]$lvMenu.Items.Add("-")
    $miCheckNow = $lvMenu.Items.Add("Check now")
    [void]$lvMenu.Items.Add("-")
    $miRemove = $lvMenu.Items.Add("Remove")

    $listContainer = New-Object System.Windows.Forms.Panel; $listContainer.Dock="Fill"
    $lv = New-Object System.Windows.Forms.ListView; $lv.Dock="Fill"; $lv.View="Details"; $lv.FullRowSelect=$true; $lv.GridLines=$false; $lv.MultiSelect=$true
    $lv.ContextMenuStrip = $lvMenu; $lv.BackColor=[System.Drawing.Color]::White; $lv.BorderStyle="None"
    foreach ($c in @(@("NAME",176),@("TYPE",78),@("TARGET",160),@("INTERVAL",74),@("STATUS",92),@("30 DAYS",68),@("RESPONSE",80),@("DETAIL",190),@("LAST CHECK",88),@("NEXT CHECK",88))) { [void]$lv.Columns.Add($c[0],$c[1]) }
    # A list has no row-height setting; an (empty) image list of this height is the usual way.
    $rowSize = New-Object System.Windows.Forms.ImageList; $rowSize.ImageSize = New-Object System.Drawing.Size(1,26); $lv.SmallImageList = $rowSize
    # DETAIL takes whatever width is left over, since it holds the longest text.
    $lv.Add_Resize({ param($sender,$e)
        if ($sender.Columns.Count -lt 10) { return }
        $used = 0; foreach ($n in 0..9) { if ($n -ne 7) { $used += $sender.Columns[$n].Width } }
        $w = [Math]::Max(140, $sender.ClientSize.Width - $used - 4)
        if ($sender.Columns[7].Width -ne $w) { $sender.Columns[7].Width = $w }
    })

    # Native ListView can't draw rounded badges or per-status row tints, so cells are
    # painted by hand. Column 4 (STATUS) becomes a badge; column 0 gets a status dot.
    $lv.OwnerDraw = $true
    Set-DoubleBuffered -Control $lv
    $lv.Add_DrawColumnHeader({
        param($sender,$e)
        Initialize-DrawCache
        $e.Graphics.FillRectangle($script:Draw.PanelBrush,$e.Bounds)
        $e.Graphics.DrawLine($script:Draw.BorderPen,$e.Bounds.Left,$e.Bounds.Bottom-1,$e.Bounds.Right,$e.Bounds.Bottom-1)
        $r = New-Object System.Drawing.RectangleF([single]($e.Bounds.X+9),[single]$e.Bounds.Y,[single]($e.Bounds.Width-12),[single]$e.Bounds.Height)
        $e.Graphics.DrawString($e.Header.Text,$script:MicroFont,$script:Draw.MutedBrush,$r,$script:Draw.Fmt)
    })
    # Cells are painted here only. DrawItem stays empty on purpose: Windows raises it on its
    # own when the mouse moves over a row, and anything painted there would cover the text.
    $lv.Add_DrawItem({ param($sender,$e) })
    $lv.Add_DrawSubItem({
        param($sender,$e)
        Initialize-DrawCache
        $status = ""
        if ($e.Item.SubItems.Count -gt 4) { $status = $e.Item.SubItems[4].Text }
        $vis = Get-StatusVisuals -Status $status
        $cell = $e.Bounds; $g = $e.Graphics
        if ($e.ColumnIndex -eq 0) { $cell = New-Object System.Drawing.Rectangle($e.Bounds.X,$e.Bounds.Y,$sender.Columns[0].Width,$e.Bounds.Height) }

        if ($e.Item.Selected) { $g.FillRectangle($script:Draw.SelBrush,$cell) }
        elseif ($e.Item.BackColor.ToArgb() -ne -1) { $b = New-Object System.Drawing.SolidBrush($e.Item.BackColor); $g.FillRectangle($b,$cell); $b.Dispose() }
        else { $g.FillRectangle($vis.RowBrush,$cell) }
        $g.DrawLine($script:Draw.HairlinePen,$cell.Left,$cell.Bottom-1,$cell.Right,$cell.Bottom-1)

        # TextRenderer draws text the way Windows itself does. The previous method smoothed it
        # differently, so a row looked like it changed font when hovering made Windows redraw it.
        if ($e.ColumnIndex -eq 4) {
            $label = if ($status) { $status } else { "-" }
            if (-not $script:Draw.Badge.ContainsKey($label)) { $script:Draw.Badge[$label] = [System.Windows.Forms.TextRenderer]::MeasureText($label,$script:BaseFont).Width + 12 }
            $pw = [Math]::Max(20,[Math]::Min($script:Draw.Badge[$label],$cell.Width-12))
            $pr = New-Object System.Drawing.Rectangle(($cell.X+8),($cell.Y+[int](($cell.Height-18)/2)),$pw,18)
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            Fill-RoundedRect -Graphics $g -Rect $pr -Radius 9 -Brush $vis.PillBrush
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::Default
            [System.Windows.Forms.TextRenderer]::DrawText($g,$label,$script:BaseFont,$pr,$vis.PillFg,$script:Draw.FlagsMid)
        } elseif ($e.ColumnIndex -eq 0) {
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.FillEllipse($vis.DotBrush,($cell.X+10),($cell.Y+[int](($cell.Height-7)/2)),7,7)
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::Default
            $r = New-Object System.Drawing.Rectangle(($cell.X+22),$cell.Y,[Math]::Max(1,$cell.Width-26),$cell.Height)
            [System.Windows.Forms.TextRenderer]::DrawText($g,$e.Item.Text,$script:BaseFont,$r,$script:Theme.Text,$script:Draw.FlagsLeft)
        } else {
            $c = if ($e.ColumnIndex -ge 8) { $script:Theme.TextMuted } else { $script:Theme.Text }
            $r = New-Object System.Drawing.Rectangle(($cell.X+6),$cell.Y,[Math]::Max(1,$cell.Width-8),$cell.Height)
            [System.Windows.Forms.TextRenderer]::DrawText($g,$e.SubItem.Text,$script:BaseFont,$r,$c,$script:Draw.FlagsLeft)
        }
    })
    # Known Windows quirk: moving onto a row can redraw it only partly. Ask for a clean
    # repaint of the row that was just entered (Microsoft's documented workaround).
    $script:UI.HoverIndex = -1
    $lv.Add_MouseMove({ param($sender,$e)
        $hit = $sender.GetItemAt(4, $e.Y); $ix = if ($hit) { $hit.Index } else { -1 }
        if ($ix -ne $script:UI.HoverIndex) { $script:UI.HoverIndex = $ix; if ($hit) { $sender.Invalidate($hit.Bounds) } }
    })
    $script:UI.ItemList = $lv
    $script:UI.SortColumn = 0; $script:UI.SortAscending = $true

    $lblEmpty = New-Object System.Windows.Forms.Label
    $lblEmpty.Text = "No items configured yet.`r`n`r`nClick ""Add..."" below to start monitoring something."
    $lblEmpty.TextAlign = "MiddleCenter"; $lblEmpty.Dock = "Fill"; $lblEmpty.ForeColor = $script:Theme.Gray
    $lblEmpty.Font = New-Object System.Drawing.Font($script:BaseFont.FontFamily, 11)
    $lblEmpty.Visible = $false
    $script:UI.ItemListEmpty = $lblEmpty

    $listContainer.Controls.Add($lv); $listContainer.Controls.Add($lblEmpty)
    $tabItems.Controls.Add($listContainer); $tabItems.Controls.Add($toolbar); $tabItems.Controls.Add($summary)


    $tabEmail = New-Object System.Windows.Forms.TabPage; $tabEmail.Text="  Email  "; $tabEmail.BackColor=[System.Drawing.Color]::White
    # ---- Mail server -----------------------------------------------------
    $secSmtp = New-SettingsSection -Parent $tabEmail -X 22 -Y 14 -W 640 -BoxHeight 142 -Title "Mail server" -Description "Where Watchdog sends from"
    $l1=New-Object System.Windows.Forms.Label;$l1.Text="Server";$l1.Location=New-Object System.Drawing.Point(12,14);$l1.AutoSize=$true
    $txtSmtp=New-Object System.Windows.Forms.TextBox;$txtSmtp.Location=New-Object System.Drawing.Point(140,11);$txtSmtp.Size=New-Object System.Drawing.Size(300,24);$txtSmtp.Text=$script:Email.SmtpServer
    $l2=New-Object System.Windows.Forms.Label;$l2.Text="Port";$l2.Location=New-Object System.Drawing.Point(456,14);$l2.AutoSize=$true
    $numPort=New-Object System.Windows.Forms.NumericUpDown;$numPort.Minimum=1;$numPort.Maximum=65535;$numPort.Value=[int]$script:Email.SmtpPort;$numPort.Location=New-Object System.Drawing.Point(494,11);$numPort.Size=New-Object System.Drawing.Size(80,24)

    $l3=New-Object System.Windows.Forms.Label;$l3.Text="Username";$l3.Location=New-Object System.Drawing.Point(12,46);$l3.AutoSize=$true
    $txtUser=New-Object System.Windows.Forms.TextBox;$txtUser.Location=New-Object System.Drawing.Point(140,43);$txtUser.Size=New-Object System.Drawing.Size(300,24);$txtUser.Text=$script:Email.Username

    $l4=New-Object System.Windows.Forms.Label;$l4.Text="Password";$l4.Location=New-Object System.Drawing.Point(12,78);$l4.AutoSize=$true
    $txtPass=New-Object System.Windows.Forms.TextBox;$txtPass.Location=New-Object System.Drawing.Point(140,75);$txtPass.Size=New-Object System.Drawing.Size(300,24);$txtPass.UseSystemPasswordChar=$true
    if (-not [string]::IsNullOrWhiteSpace($script:Email.EncryptedPassword)) { $txtPass.Text="********"; $txtPass.Tag="unchanged" }
    $txtPass.Add_TextChanged({ param($s,$e) $s.Tag=$null })
    $chkSsl=New-Object System.Windows.Forms.CheckBox;$chkSsl.Text="Use SSL/TLS";$chkSsl.Location=New-Object System.Drawing.Point(456,77);$chkSsl.AutoSize=$true;$chkSsl.Checked=[bool]$script:Email.UseSSL
    # Surfaced up-front rather than only after a failed send - it's the single most
    # common reason a first-time setup doesn't work.
    $lblPassHint=New-Object System.Windows.Forms.Label;$lblPassHint.Text="Office 365 and Gmail need an app password here, not your normal sign-in password.";$lblPassHint.ForeColor=$script:Theme.TextMuted;$lblPassHint.Location=New-Object System.Drawing.Point(140,104);$lblPassHint.AutoSize=$true
    $secSmtp.Controls.AddRange(@($l1,$txtSmtp,$l2,$numPort,$l3,$txtUser,$l4,$txtPass,$chkSsl,$lblPassHint))

    # ---- Addresses -------------------------------------------------------
    $secAddr = New-SettingsSection -Parent $tabEmail -X 22 -Y 212 -W 640 -BoxHeight 122 -Title "Addresses" -Description ""
    $l5=New-Object System.Windows.Forms.Label;$l5.Text="Send from";$l5.Location=New-Object System.Drawing.Point(12,14);$l5.AutoSize=$true
    $txtFrom=New-Object System.Windows.Forms.TextBox;$txtFrom.Location=New-Object System.Drawing.Point(140,11);$txtFrom.Size=New-Object System.Drawing.Size(434,24);$txtFrom.Text=$script:Email.From
    $l6=New-Object System.Windows.Forms.Label;$l6.Text="Send to";$l6.Location=New-Object System.Drawing.Point(12,46);$l6.AutoSize=$true
    $txtTo=New-Object System.Windows.Forms.TextBox;$txtTo.Location=New-Object System.Drawing.Point(140,43);$txtTo.Size=New-Object System.Drawing.Size(434,24);$txtTo.Text=$script:Email.To
    $lblToHint=New-Object System.Windows.Forms.Label;$lblToHint.Text="Separate multiple recipients with a semicolon.";$lblToHint.ForeColor=$script:Theme.TextMuted;$lblToHint.Location=New-Object System.Drawing.Point(140,70);$lblToHint.AutoSize=$true
    $l7=New-Object System.Windows.Forms.Label;$l7.Text="Extra subject tag";$l7.Location=New-Object System.Drawing.Point(12,94);$l7.AutoSize=$true
    $txtPrefix=New-Object System.Windows.Forms.TextBox;$txtPrefix.Location=New-Object System.Drawing.Point(140,91);$txtPrefix.Size=New-Object System.Drawing.Size(160,24);$txtPrefix.Text=$script:Email.SubjectPrefix
    $lblPrefixHint=New-Object System.Windows.Forms.Label;$lblPrefixHint.Text="Optional - the app and machine name are already in the sender.";$lblPrefixHint.ForeColor=$script:Theme.TextMuted;$lblPrefixHint.Location=New-Object System.Drawing.Point(310,94);$lblPrefixHint.AutoSize=$true
    $secAddr.Controls.AddRange(@($l5,$txtFrom,$l6,$txtTo,$lblToHint,$l7,$txtPrefix,$lblPrefixHint))

    # ---- Check it works --------------------------------------------------
    $secTest = New-SettingsSection -Parent $tabEmail -X 22 -Y 370 -W 640 -BoxHeight 56 -Title "Check it works" -Description ""
    $btnTest=New-Object System.Windows.Forms.Button;$btnTest.Text="Send test email";$btnTest.Location=New-Object System.Drawing.Point(12,12);$btnTest.Size=New-Object System.Drawing.Size(150,30)
    $lblTest=New-Object System.Windows.Forms.Label;$lblTest.Location=New-Object System.Drawing.Point(176,19);$lblTest.AutoSize=$true
    $secTest.Controls.AddRange(@($btnTest,$lblTest))

    $script:UI.TxtSmtp=$txtSmtp;$script:UI.NumPort=$numPort;$script:UI.ChkSsl=$chkSsl;$script:UI.TxtUser=$txtUser;$script:UI.TxtPass=$txtPass
    $script:UI.TxtFrom=$txtFrom;$script:UI.TxtTo=$txtTo;$script:UI.TxtPrefix=$txtPrefix;$script:UI.LblTest=$lblTest;$script:UI.BtnTest=$btnTest

    $tabGen = New-Object System.Windows.Forms.TabPage; $tabGen.Text="  General  "; $tabGen.BackColor=[System.Drawing.Color]::White
    $tabGen.AutoScroll = $true   # grouped sections are taller than the window; let it scroll rather than cram

    # ---- Window and tray -------------------------------------------------
    $secTray = New-SettingsSection -Parent $tabGen -X 22 -Y 14 -W 640 -BoxHeight 94 -Title "Window and tray" -Description "How the app behaves on your desktop"
    $chkBalloon=New-Object System.Windows.Forms.CheckBox;$chkBalloon.Text="Show tray balloon notifications";$chkBalloon.Location=New-Object System.Drawing.Point(12,10);$chkBalloon.AutoSize=$true;$chkBalloon.Checked=[bool]$script:General.ShowBalloonTips
    $chkMin=New-Object System.Windows.Forms.CheckBox;$chkMin.Text="Minimize to tray when closing the window";$chkMin.Location=New-Object System.Drawing.Point(12,36);$chkMin.AutoSize=$true;$chkMin.Checked=[bool]$script:General.MinimizeToTrayOnClose
    $chkStartMin=New-Object System.Windows.Forms.CheckBox;$chkStartMin.Text="Start minimized";$chkStartMin.Location=New-Object System.Drawing.Point(12,62);$chkStartMin.AutoSize=$true;$chkStartMin.Checked=[bool]$script:General.StartMinimized
    $secTray.Controls.AddRange(@($chkBalloon,$chkMin,$chkStartMin))

    # ---- Alerting --------------------------------------------------------
    $secAlert = New-SettingsSection -Parent $tabGen -X 22 -Y 164 -W 640 -BoxHeight 176 -Title "Alerting" -Description "When and how often Watchdog emails you"
    $lblGrace=New-Object System.Windows.Forms.Label;$lblGrace.Text="Startup grace period after a reboot";$lblGrace.Location=New-Object System.Drawing.Point(12,13);$lblGrace.AutoSize=$true
    $numGrace=New-Object System.Windows.Forms.NumericUpDown;$numGrace.Minimum=0;$numGrace.Maximum=120;$numGrace.Value=[Math]::Min(120,[Math]::Max(0,[int]$script:General.StartupGraceMinutes));$numGrace.Location=New-Object System.Drawing.Point(400,10);$numGrace.Size=New-Object System.Drawing.Size(60,24)
    $lblGraceU=New-Object System.Windows.Forms.Label;$lblGraceU.Text="minutes";$lblGraceU.ForeColor=$script:Theme.TextMuted;$lblGraceU.Location=New-Object System.Drawing.Point(468,13);$lblGraceU.AutoSize=$true
    $lblGraceH=New-Object System.Windows.Forms.Label;$lblGraceH.Text="After a real reboot, hold off on alerts and auto-restarts while things start up. 0 turns this off.";$lblGraceH.ForeColor=$script:Theme.TextMuted;$lblGraceH.Location=New-Object System.Drawing.Point(12,34);$lblGraceH.AutoSize=$true

    $lblBatch=New-Object System.Windows.Forms.Label;$lblBatch.Text="Group alerts that happen close together";$lblBatch.Location=New-Object System.Drawing.Point(12,62);$lblBatch.AutoSize=$true
    $numBatch=New-Object System.Windows.Forms.NumericUpDown;$numBatch.Minimum=0;$numBatch.Maximum=600;$numBatch.Value=[Math]::Min(600,[Math]::Max(0,[int]$script:General.AlertBatchWindowSec));$numBatch.Location=New-Object System.Drawing.Point(400,59);$numBatch.Size=New-Object System.Drawing.Size(60,24)
    $lblBatchU=New-Object System.Windows.Forms.Label;$lblBatchU.Text="seconds";$lblBatchU.ForeColor=$script:Theme.TextMuted;$lblBatchU.Location=New-Object System.Drawing.Point(468,62);$lblBatchU.AutoSize=$true
    $lblBatchH=New-Object System.Windows.Forms.Label;$lblBatchH.Text="If several things fail at once, send one combined email instead of several. 0 sends each immediately.";$lblBatchH.ForeColor=$script:Theme.TextMuted;$lblBatchH.Location=New-Object System.Drawing.Point(12,83);$lblBatchH.AutoSize=$true

    $lblRestartNotify=New-Object System.Windows.Forms.Label;$lblRestartNotify.Text="Notify when this server restarts";$lblRestartNotify.Location=New-Object System.Drawing.Point(12,111);$lblRestartNotify.AutoSize=$true
    $cmbRestartNotify=New-Object System.Windows.Forms.ComboBox;$cmbRestartNotify.DropDownStyle="DropDownList";$cmbRestartNotify.Location=New-Object System.Drawing.Point(400,108);$cmbRestartNotify.Size=New-Object System.Drawing.Size(200,24)
    [void]$cmbRestartNotify.Items.AddRange(@("Off","Unexpected outages only","All restarts"))
    $cmbRestartNotify.SelectedItem = switch ("$($script:General.RestartNotifyMode)") { 'UnexpectedOnly' { "Unexpected outages only" } 'All' { "All restarts" } default { "Off" } }

    $chkHb=New-Object System.Windows.Forms.CheckBox;$chkHb.Text="Send a daily heartbeat email at";$chkHb.Location=New-Object System.Drawing.Point(12,144);$chkHb.AutoSize=$true;$chkHb.Checked=[bool]$script:General.DailyHeartbeat
    $numHb=New-Object System.Windows.Forms.NumericUpDown;$numHb.Minimum=0;$numHb.Maximum=23;$numHb.Value=[Math]::Min(23,[Math]::Max(0,[int]$script:General.HeartbeatHour));$numHb.Location=New-Object System.Drawing.Point(400,141);$numHb.Size=New-Object System.Drawing.Size(60,24)
    $lblHbU=New-Object System.Windows.Forms.Label;$lblHbU.Text=":00, to show it is still alive";$lblHbU.ForeColor=$script:Theme.TextMuted;$lblHbU.Location=New-Object System.Drawing.Point(468,144);$lblHbU.AutoSize=$true
    $secAlert.Controls.AddRange(@($lblGrace,$numGrace,$lblGraceU,$lblGraceH,$lblBatch,$numBatch,$lblBatchU,$lblBatchH,$lblRestartNotify,$cmbRestartNotify,$chkHb,$numHb,$lblHbU))

    # ---- Start with Windows ---------------------------------------------
    $secBoot = New-SettingsSection -Parent $tabGen -X 22 -Y 396 -W 640 -BoxHeight 92 -Title "Start with Windows" -Description "Runs as SYSTEM at boot, before anyone logs in - no password needed"
    $lblBoot=New-Object System.Windows.Forms.Label;$lblBoot.Location=New-Object System.Drawing.Point(12,12);$lblBoot.AutoSize=$true;$lblBoot.Font=$script:BoldFont
    $btnBootInstall=New-Object System.Windows.Forms.Button;$btnBootInstall.Text="Install startup task";$btnBootInstall.Location=New-Object System.Drawing.Point(12,38);$btnBootInstall.Size=New-Object System.Drawing.Size(160,32)
    $btnBootRemove=New-Object System.Windows.Forms.Button;$btnBootRemove.Text="Remove startup task";$btnBootRemove.Location=New-Object System.Drawing.Point(182,38);$btnBootRemove.Size=New-Object System.Drawing.Size(160,32)
    $chkStartup=New-Object System.Windows.Forms.CheckBox;$chkStartup.Text="Also run at my login (shows the tray icon)";$chkStartup.Location=New-Object System.Drawing.Point(360,45);$chkStartup.AutoSize=$true;$chkStartup.Checked=[bool]$script:General.RunAtStartup
    $secBoot.Controls.AddRange(@($lblBoot,$btnBootInstall,$btnBootRemove,$chkStartup))

    # ---- This machine ----------------------------------------------------
    $secMachine = New-SettingsSection -Parent $tabGen -X 22 -Y 544 -W 640 -BoxHeight 62 -Title "This machine" -Description ""
    $lblInst=New-Object System.Windows.Forms.Label;$lblInst.Text="Name shown in alert emails";$lblInst.Location=New-Object System.Drawing.Point(12,14);$lblInst.AutoSize=$true
    $txtInstance=New-Object System.Windows.Forms.TextBox;$txtInstance.Location=New-Object System.Drawing.Point(400,11);$txtInstance.Size=New-Object System.Drawing.Size(200,24);$txtInstance.Text=$script:General.InstanceName
    # Hint sits UNDERNEATH with the full box width to itself - the old right-hand position
    # had ~30px of room and clipped to just "blank". It also states the resolved value
    # rather than pointing at an empty box.
    $lblInstHint=New-Object System.Windows.Forms.Label;$lblInstHint.ForeColor=$script:Theme.TextMuted;$lblInstHint.Location=New-Object System.Drawing.Point(12,38);$lblInstHint.AutoSize=$true
    $lblInstHint.Text="Leave blank to use the computer name. Alerts will say: Watchdog ($(Get-InstanceName))"
    $txtInstance.Add_TextChanged({
        $shown = if ([string]::IsNullOrWhiteSpace($script:UI.TxtInstance.Text)) { $env:COMPUTERNAME } else { $script:UI.TxtInstance.Text.Trim() }
        $script:UI.LblInstHint.Text = "Leave blank to use the computer name. Alerts will say: Watchdog ($shown)"
    })
    $secMachine.Controls.AddRange(@($lblInst,$txtInstance,$lblInstHint))
    $script:UI.LblInstHint=$lblInstHint

    # ---- Web page --------------------------------------------------------
    $secWeb = New-SettingsSection -Parent $tabGen -X 22 -Y 638 -W 640 -BoxHeight 188 -Title "Web page" -Description "Everything in this app, from a browser. Sign in with a Windows account that is an administrator here."
    $chkWeb=New-Object System.Windows.Forms.CheckBox;$chkWeb.Text="Turn on the web page";$chkWeb.Location=New-Object System.Drawing.Point(12,12);$chkWeb.AutoSize=$true;$chkWeb.Checked=[bool]$script:General.WebEnabled
    $btnWebOpen=New-Object System.Windows.Forms.Button;$btnWebOpen.Text="Open web page";$btnWebOpen.Location=New-Object System.Drawing.Point(480,8);$btnWebOpen.Size=New-Object System.Drawing.Size(148,30)
    $chkWebRemote=New-Object System.Windows.Forms.CheckBox;$chkWebRemote.Text="Allow other computers to open it (also opens the port in Windows Firewall)";$chkWebRemote.Location=New-Object System.Drawing.Point(12,42);$chkWebRemote.AutoSize=$true;$chkWebRemote.Checked=[bool]$script:General.WebAllowRemote
    $lblWebPort=New-Object System.Windows.Forms.Label;$lblWebPort.Text="Port";$lblWebPort.Location=New-Object System.Drawing.Point(12,75);$lblWebPort.AutoSize=$true
    $numWebPort=New-Object System.Windows.Forms.NumericUpDown;$numWebPort.Minimum=1024;$numWebPort.Maximum=65535;$numWebPort.Value=[Math]::Min(65535,[Math]::Max(1024,[int]$script:General.WebPort));$numWebPort.Location=New-Object System.Drawing.Point(320,72);$numWebPort.Size=New-Object System.Drawing.Size(80,24)
    $lblWebAdmin=New-Object System.Windows.Forms.Label;$lblWebAdmin.Text="Extra group with full control (DOMAIN\Group)";$lblWebAdmin.Location=New-Object System.Drawing.Point(12,105);$lblWebAdmin.AutoSize=$true
    $txtWebAdmin=New-Object System.Windows.Forms.TextBox;$txtWebAdmin.Location=New-Object System.Drawing.Point(320,102);$txtWebAdmin.Size=New-Object System.Drawing.Size(308,24);$txtWebAdmin.Text="$($script:General.WebAdminGroup)"
    $lblWebView=New-Object System.Windows.Forms.Label;$lblWebView.Text="Group that can look but not change";$lblWebView.Location=New-Object System.Drawing.Point(12,135);$lblWebView.AutoSize=$true
    $txtWebView=New-Object System.Windows.Forms.TextBox;$txtWebView.Location=New-Object System.Drawing.Point(320,132);$txtWebView.Size=New-Object System.Drawing.Size(308,24);$txtWebView.Text="$($script:General.WebViewerGroup)"
    $lblWebStatus=New-Object System.Windows.Forms.Label;$lblWebStatus.Text="Status: $($script:WebStatus)";$lblWebStatus.ForeColor=$script:Theme.TextMuted;$lblWebStatus.AutoSize=$false;$lblWebStatus.AutoEllipsis=$true;$lblWebStatus.Location=New-Object System.Drawing.Point(12,164);$lblWebStatus.Size=New-Object System.Drawing.Size(616,18)
    $secWeb.Controls.AddRange(@($chkWeb,$btnWebOpen,$chkWebRemote,$lblWebPort,$numWebPort,$lblWebAdmin,$txtWebAdmin,$lblWebView,$txtWebView,$lblWebStatus))
    $script:UI.ChkWeb=$chkWeb;$script:UI.ChkWebRemote=$chkWebRemote;$script:UI.NumWebPort=$numWebPort;$script:UI.TxtWebAdmin=$txtWebAdmin;$script:UI.TxtWebView=$txtWebView;$script:UI.LblWebStatus=$lblWebStatus
    $btnWebOpen.Add_Click({ try { Start-Process (Get-WebUrl) } catch { Write-Log "Could not open the browser: $($_.Exception.Message)" } })

    # ---- Advanced --------------------------------------------------------
    $secAdv = New-SettingsSection -Parent $tabGen -X 22 -Y 878 -W 640 -BoxHeight 148 -Title "Advanced" -Description "Leave these alone unless you need them"
    $lg=New-Object System.Windows.Forms.Label;$lg.Text="Scheduler tick interval";$lg.Location=New-Object System.Drawing.Point(12,13);$lg.AutoSize=$true
    $numRes=New-Object System.Windows.Forms.NumericUpDown;$numRes.Minimum=1;$numRes.Maximum=60;$numRes.Value=[Math]::Max(1,[int]$script:General.SchedulerResolutionSec);$numRes.Location=New-Object System.Drawing.Point(400,10);$numRes.Size=New-Object System.Drawing.Size(60,24)
    $lgHint=New-Object System.Windows.Forms.Label;$lgHint.Text="seconds between scans";$lgHint.ForeColor=$script:Theme.TextMuted;$lgHint.Location=New-Object System.Drawing.Point(468,13);$lgHint.AutoSize=$true

    $chkExperimental=New-Object System.Windows.Forms.CheckBox;$chkExperimental.Text="Show experimental monitor types";$chkExperimental.Location=New-Object System.Drawing.Point(12,46);$chkExperimental.AutoSize=$true;$chkExperimental.Checked=[bool]$script:General.ExperimentalFeaturesEnabled
    $lblExpHint=New-Object System.Windows.Forms.Label;$lblExpHint.Text="Adds VM service and VM process (Hyper-V) to the monitor type list. These need guest`r`ncredentials and are less tested than the rest.";$lblExpHint.ForeColor=$script:Theme.TextMuted;$lblExpHint.Location=New-Object System.Drawing.Point(30,68);$lblExpHint.AutoSize=$true

    $btnExport=New-Object System.Windows.Forms.Button;$btnExport.Text="Export config...";$btnExport.Location=New-Object System.Drawing.Point(12,108);$btnExport.Size=New-Object System.Drawing.Size(150,30)
    $btnImport=New-Object System.Windows.Forms.Button;$btnImport.Text="Import config...";$btnImport.Location=New-Object System.Drawing.Point(172,108);$btnImport.Size=New-Object System.Drawing.Size(150,30)
    $btnOpenCfg=New-Object System.Windows.Forms.Button;$btnOpenCfg.Text="Open config folder";$btnOpenCfg.Location=New-Object System.Drawing.Point(332,108);$btnOpenCfg.Size=New-Object System.Drawing.Size(160,30)
    $secAdv.Controls.AddRange(@($lg,$numRes,$lgHint,$chkExperimental,$lblExpHint,$btnExport,$btnImport,$btnOpenCfg))

    $lblCfg=New-Object System.Windows.Forms.Label;$lblCfg.Text="Config folder: $script:ConfigDir";$lblCfg.ForeColor=$script:Theme.TextMuted;$lblCfg.Location=New-Object System.Drawing.Point(22,1076);$lblCfg.AutoSize=$true
    $tabGen.Controls.Add($lblCfg)

    $script:UI.NumRes=$numRes;$script:UI.ChkBalloon=$chkBalloon;$script:UI.ChkMin=$chkMin;$script:UI.ChkStartMin=$chkStartMin;$script:UI.ChkStartup=$chkStartup
    $script:UI.ChkHb=$chkHb;$script:UI.NumHb=$numHb;$script:UI.TxtInstance=$txtInstance;$script:UI.NumGrace=$numGrace;$script:UI.NumBatch=$numBatch;$script:UI.CmbRestartNotify=$cmbRestartNotify
    $script:UI.ChkExperimental=$chkExperimental
    $script:UI.LblBoot=$lblBoot;$script:UI.BtnBootInstall=$btnBootInstall;$script:UI.BtnBootRemove=$btnBootRemove;$script:UI.BtnExport=$btnExport;$script:UI.BtnImport=$btnImport;$script:UI.BtnOpenCfg=$btnOpenCfg

    $tabLog = New-Object System.Windows.Forms.TabPage; $tabLog.Text="  Log  "; $tabLog.BackColor=[System.Drawing.Color]::White
    $logBar = New-Object System.Windows.Forms.Panel; $logBar.Dock="Top"; $logBar.Height=44; $logBar.BackColor=[System.Drawing.Color]::White
    $txtLogFilter = New-Object System.Windows.Forms.TextBox; $txtLogFilter.Location=New-Object System.Drawing.Point(14,9); $txtLogFilter.Size=New-Object System.Drawing.Size(300,24)
    $btnLogCopy = New-Object System.Windows.Forms.Button; $btnLogCopy.Text="Copy"; $btnLogCopy.Location=New-Object System.Drawing.Point(324,8); $btnLogCopy.Size=New-Object System.Drawing.Size(80,26)
    $btnLogOpen = New-Object System.Windows.Forms.Button; $btnLogOpen.Text="Open log file"; $btnLogOpen.Location=New-Object System.Drawing.Point(412,8); $btnLogOpen.Size=New-Object System.Drawing.Size(110,26)
    $chkLogFollow = New-Object System.Windows.Forms.CheckBox; $chkLogFollow.Text="Follow new entries"; $chkLogFollow.Location=New-Object System.Drawing.Point(534,12); $chkLogFollow.AutoSize=$true; $chkLogFollow.Checked=$true
    $logBar.Controls.AddRange(@($txtLogFilter,$btnLogCopy,$btnLogOpen,$chkLogFollow))

    $logBox = New-Object System.Windows.Forms.RichTextBox
    $logBox.ReadOnly=$true; $logBox.Dock="Fill"; $logBox.Font=New-Object System.Drawing.Font("Consolas",9)
    $logBox.BackColor=[System.Drawing.Color]::White; $logBox.BorderStyle="None"; $logBox.ForeColor=$script:Theme.Text
    $logBox.DetectUrls=$false
    $tabLog.Controls.Add($logBox); $tabLog.Controls.Add($logBar)
    $script:UI.LogBox=$logBox; $script:UI.TxtLogFilter=$txtLogFilter; $script:UI.ChkLogFollow=$chkLogFollow

    $btnLogCopy.Add_Click({
        try { if ($script:UI.LogBox.TextLength -gt 0) { [System.Windows.Forms.Clipboard]::SetText($script:UI.LogBox.Text) } } catch { }
    })
    $btnLogOpen.Add_Click({
        try { Start-Process notepad.exe -ArgumentList "`"$($script:LogPath)`"" } catch { Write-Log "Could not open the log file: $($_.Exception.Message)" }
    })
    # Filtering re-reads the file rather than trying to unpick the RichTextBox, so the
    # colours stay correct and nothing is lost when the filter is cleared.
    $txtLogFilter.Add_TextChanged({ Reload-LogView })

    $tabHelp = New-Object System.Windows.Forms.TabPage; $tabHelp.Text="  Help  "; $tabHelp.BackColor=[System.Drawing.Color]::White
    $rtbHelp = New-Object System.Windows.Forms.RichTextBox
    $rtbHelp.Dock="Fill"; $rtbHelp.ReadOnly=$true; $rtbHelp.BorderStyle="None"; $rtbHelp.BackColor=[System.Drawing.Color]::White
    $rtbHelp.Font = $script:BaseFont; $rtbHelp.DetectUrls = $false
    Populate-HelpText -Box $rtbHelp
    $helpBottom = New-Object System.Windows.Forms.Panel; $helpBottom.Dock="Bottom"; $helpBottom.Height=44; $helpBottom.BackColor=$script:Theme.Panel
    $btnOpenConfigFolder = New-Object System.Windows.Forms.Button
    $btnOpenConfigFolder.Text = "Open Config Folder"; $btnOpenConfigFolder.Location = New-Object System.Drawing.Point(14,7); $btnOpenConfigFolder.Size = New-Object System.Drawing.Size(160,30)
    $btnOpenConfigFolder.Add_Click({ try { Start-Process explorer.exe -ArgumentList "`"$($script:ConfigDir)`"" } catch { } })
    $helpBottom.Controls.Add($btnOpenConfigFolder)
    $tabHelp.Controls.Add($rtbHelp); $tabHelp.Controls.Add($helpBottom)

    $tabs.Controls.AddRange(@($tabItems,$tabEmail,$tabGen,$tabLog,$tabHelp))

    $bottom = New-Object System.Windows.Forms.Panel; $bottom.Dock="Bottom"; $bottom.Height=50; $bottom.BackColor=$script:Theme.FooterBg
    $btnSave=New-Object System.Windows.Forms.Button;$btnSave.Text="Save settings";$btnSave.Location=New-Object System.Drawing.Point(14,9);$btnSave.Size=New-Object System.Drawing.Size(140,32)
    Set-FlatButton -Button $btnSave -Primary
    $btnHide=New-Object System.Windows.Forms.Button;$btnHide.Text="Minimize to tray";$btnHide.Location=New-Object System.Drawing.Point(164,9);$btnHide.Size=New-Object System.Drawing.Size(140,32)
    Set-FlatButton -Button $btnHide -Dark
    $statusBar=New-Object System.Windows.Forms.Label;$statusBar.AutoSize=$true;$statusBar.Location=New-Object System.Drawing.Point(320,18);$statusBar.ForeColor=$script:Theme.FooterText;$statusBar.Font=$script:BaseFont
    $ftRight=New-Object System.Windows.Forms.Panel;$ftRight.Dock="Right";$ftRight.Width=90;$ftRight.BackColor=$script:Theme.FooterBg
    $lblVer=New-Object System.Windows.Forms.Label;$lblVer.Text="v$($script:AppVersion)";$lblVer.ForeColor=$script:Theme.FooterText;$lblVer.Font=$script:BaseFont
    $lblVer.AutoSize=$false;$lblVer.TextAlign="MiddleRight";$lblVer.Size=New-Object System.Drawing.Size(72,18);$lblVer.Location=New-Object System.Drawing.Point(4,18)
    $ftRight.Controls.Add($lblVer)
    $bottom.Controls.AddRange(@($btnSave,$btnHide,$statusBar)); $bottom.Controls.Add($ftRight); $script:UI.StatusBar=$statusBar

    $form.Controls.Add($tabs); $form.Controls.Add($bottom); $form.Controls.Add($header)

    # Buffer every container that repaints during a resize drag, not just the list.
    foreach ($c in @($form,$tabs,$tabItems,$tabGen,$tabEmail,$tabLog,$tabHelp,$summary,$toolbar,$header,$bottom,$listContainer)) {
        if ($c) { Set-DoubleBuffered -Control $c }
    }
    # Freeze layout while the window edge is being dragged, then do one repaint at the
    # end - otherwise every mouse-move retriggers a full owner-drawn relayout.
    $form.Add_ResizeBegin({ $script:UI.Form.SuspendLayout() })
    $form.Add_ResizeEnd({
        $script:UI.Form.ResumeLayout($true)
        if ($script:UI.ItemList) { $script:UI.ItemList.Refresh() }
    })

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $mOpen=$menu.Items.Add("Open Dashboard"); $mCheck=$menu.Items.Add("Check Now"); [void]$menu.Items.Add("-")
    $mPause=$menu.Items.Add("Pause Monitoring"); $mPause.CheckOnClick=$true; [void]$menu.Items.Add("-"); $mExit=$menu.Items.Add("Exit")
    $mMaint=New-Object System.Windows.Forms.ToolStripMenuItem("Maintenance mode for 1 hour"); $menu.Items.Insert(4,$mMaint)
    $mWeb=New-Object System.Windows.Forms.ToolStripMenuItem("Open web page"); $menu.Items.Insert(1,$mWeb)
    $mWeb.Add_Click({ try { Start-Process (Get-WebUrl) } catch { } })
    $mMaint.Add_Click({
        $min = if (Test-InMaintenance) { 0 } else { 60 }
        if ($script:IsPrimaryInstance) { Set-Maintenance -Minutes $min -By "$env:USERDOMAIN\$env:USERNAME" } else { Send-ViewerCommand -Op 'maintenance' -Body @{ minutes=$min } }
        Update-TrayStatus
    })
    $script:UI.MenuPause=$mPause; $script:UI.MenuMaint=$mMaint; Set-ViewerControls
    $tray = New-Object System.Windows.Forms.NotifyIcon; $tray.Text="Watchdog - starting"; $tray.Icon=$script:Icons['Gray']; $tray.ContextMenuStrip=$menu; $tray.Visible=$true
    $script:UI.Tray=$tray

    $timer = New-Object System.Windows.Forms.Timer; $timer.Interval=500     # cheap when idle; due checks still follow the scheduler setting
    $timer.Add_Tick({ Invoke-SchedulerTick }); $script:UI.Timer=$timer

    $btnAdd.Add_Click({
        $n = Show-ItemEditor -Existing $null
        if ($n) { [void]$script:Items.Add($n); Ensure-ItemState -Item $n; $script:ItemState[$n.Id].NextCheckTime=Get-Date; $script:NextDueScan=[datetime]::MinValue; Write-Log "Added: $($n.Name)"; [void](Save-AppConfig); Update-Dashboard }
    })
    $btnEdit.Add_Click({
        if ($script:UI.ItemList.SelectedItems.Count -eq 0) { return }
        $id=$script:UI.ItemList.SelectedItems[0].Tag
        $ex=$script:Items | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if (-not $ex) { return }
        $u=Show-ItemEditor -Existing $ex
        if ($u) { Set-ItemInPlace -Old $ex -New $u; $script:NextDueScan=[datetime]::MinValue; Write-Log "Edited: $($u.Name)"; [void](Save-AppConfig); Update-Dashboard }
    })
    $script:UI.ItemList.Add_DoubleClick({ $script:UI.BtnEdit.PerformClick() })

    # Right-click selects the row under the cursor first (ListView doesn't do this on
    # its own), so the context menu always acts on the row you actually clicked.
    $script:UI.ItemList.Add_MouseUp({ param($s,$e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
            $hit = $script:UI.ItemList.HitTest($e.X, $e.Y)
            if ($hit.Item -and -not $hit.Item.Selected) {
                $script:UI.ItemList.SelectedItems.Clear() | Out-Null
                $hit.Item.Selected = $true
            }
        }
    })

    $btnDup.Add_Click({
        if ($script:UI.ItemList.SelectedItems.Count -eq 0) { return }
        $ids = @($script:UI.ItemList.SelectedItems | ForEach-Object { $_.Tag })
        $copied = 0
        foreach ($id in $ids) {
            $ex = $script:Items | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            if (-not $ex) { continue }
            $clone = $ex | Select-Object *
            $clone.Id = [guid]::NewGuid().ToString()
            $clone.Name = "$($ex.Name) (copy)"
            [void]$script:Items.Add($clone); Ensure-ItemState -Item $clone
            $copied++
        }
        if ($copied -gt 0) { Write-Log "Duplicated $copied item(s)."; [void](Save-AppConfig); Update-Dashboard }
    })

    $removeSelected = {
        if ($script:UI.ItemList.SelectedItems.Count -eq 0) { return }
        $ids = @($script:UI.ItemList.SelectedItems | ForEach-Object { $_.Tag })
        $names = @($script:Items | Where-Object { $_.Id -in $ids } | ForEach-Object { $_.Name })
        $prompt = if ($ids.Count -eq 1) { "Remove '$($names[0])'?" } else { "Remove $($ids.Count) items?`r`n`r`n$($names -join "`r`n")" }
        if ([System.Windows.Forms.MessageBox]::Show($prompt,"Confirm","YesNo","Question") -eq [System.Windows.Forms.DialogResult]::Yes) {
            $keep=New-Object System.Collections.ArrayList
            foreach($x in $script:Items){ if($x.Id -notin $ids){[void]$keep.Add($x)} }
            $script:Items=$keep
            Remove-OrphanState
            Write-Log "Removed $($ids.Count) item(s)."; [void](Save-AppConfig); Update-Dashboard
        }
    }
    $btnRemove.Add_Click($removeSelected)
    $miRemove.Add_Click($removeSelected)

    $btnEnableSel.Add_Click({ Set-SelectedItemsEnabled -NewEnabled $true })
    $btnDisableSel.Add_Click({ Set-SelectedItemsEnabled -NewEnabled $false })
    $miEnable.Add_Click({ Set-SelectedItemsEnabled -NewEnabled $true })
    $miDisable.Add_Click({ Set-SelectedItemsEnabled -NewEnabled $false })
    $miEdit.Add_Click({ $script:UI.BtnEdit.PerformClick() })
    $miDup.Add_Click({ $script:UI.BtnDup.PerformClick() })
    $miCheckNow.Add_Click({
        $ids = @($script:UI.ItemList.SelectedItems | ForEach-Object { "$($_.Tag)" })
        if ($ids.Count -eq 0) { return }
        if ($script:IsPrimaryInstance) { [void](Invoke-WebOperation -Op 'check' -Body ([PSCustomObject]@{ ids=$ids }) -User 'window' -Cmd $null) } else { Send-ViewerCommand -Op 'check' -Body @{ ids=$ids } }
    })

    $txtFilter.Add_TextChanged({ Update-Dashboard })

    $script:UI.ItemList.Add_ColumnClick({ param($s,$e)
        if ($script:UI.SortColumn -eq $e.Column) { $script:UI.SortAscending = -not $script:UI.SortAscending }
        else { $script:UI.SortColumn = $e.Column; $script:UI.SortAscending = $true }
        Update-Dashboard
    })

    $btnCheck.Add_Click({ Invoke-CheckAllNow })
    $mCheck.Add_Click({ Invoke-CheckAllNow })

    $btnTest.Add_Click({
        Apply-EmailFromUI
        $script:UI.BtnTest.Enabled = $false
        $script:UI.LblTest.ForeColor=$script:Theme.Text; $script:UI.LblTest.Text="Sending..."
        $script:LastTestEmail = $null; $before = $script:PendingSends.Count
        Send-TestEmail
        if ($script:PendingSends.Count -eq $before) {     # refused before sending (nothing filled in, or a bad address)
            $script:UI.BtnTest.Enabled = $true; $script:UI.LblTest.ForeColor=$script:Theme.Red
            $script:UI.LblTest.Text = if ($script:LastTestEmail) { $script:LastTestEmail.Error } else { "Fill in the server and 'Send to' first." }
        }
    })

    $btnSave.Add_Click({
        $script:General.SchedulerResolutionSec=[int]$script:UI.NumRes.Value
        $script:General.ShowBalloonTips=$script:UI.ChkBalloon.Checked
        $script:General.MinimizeToTrayOnClose=$script:UI.ChkMin.Checked
        $script:General.StartMinimized=$script:UI.ChkStartMin.Checked
        $script:General.RunAtStartup=$script:UI.ChkStartup.Checked
        $script:General.DailyHeartbeat=$script:UI.ChkHb.Checked
        $script:General.HeartbeatHour=[int]$script:UI.NumHb.Value
        $script:General.InstanceName=$script:UI.TxtInstance.Text.Trim()
        $script:General.StartupGraceMinutes=[int]$script:UI.NumGrace.Value
        $script:General.AlertBatchWindowSec=[int]$script:UI.NumBatch.Value
        $script:General.RestartNotifyMode = switch ("$($script:UI.CmbRestartNotify.SelectedItem)") { "Unexpected outages only" { 'UnexpectedOnly' } "All restarts" { 'All' } default { 'Off' } }
        $script:General.ExperimentalFeaturesEnabled = [bool]$script:UI.ChkExperimental.Checked
        $script:General.WebEnabled=[bool]$script:UI.ChkWeb.Checked; $script:General.WebAllowRemote=[bool]$script:UI.ChkWebRemote.Checked; $script:General.WebPort=[int]$script:UI.NumWebPort.Value
        $script:General.WebAdminGroup=$script:UI.TxtWebAdmin.Text.Trim(); $script:General.WebViewerGroup=$script:UI.TxtWebView.Text.Trim()
        Apply-EmailFromUI
        if (-not (Save-AppConfig)) {
            [System.Windows.Forms.MessageBox]::Show("The settings could not be saved. See the Log tab for the reason.","Save settings","OK","Warning")|Out-Null; return
        }
        Set-StartupRegistration -Enable $script:General.RunAtStartup
        Request-WebRestartIfChanged; Update-TimerInterval
        Write-Log "Settings saved."; $script:UI.StatusBar.Text="Settings saved at $((Get-Date).ToString('HH:mm:ss'))"
    })

    $btnHide.Add_Click({ $script:UI.Form.Hide() })
    $mOpen.Add_Click({ $script:UI.Form.Show(); $script:UI.Form.WindowState="Normal"; $script:UI.Form.Activate() })
    $tray.Add_DoubleClick({ $script:UI.Form.Show(); $script:UI.Form.WindowState="Normal"; $script:UI.Form.Activate() })
    $mPause.Add_Click({ param($s,$e)
        $script:IsPaused=$s.Checked
        if ($script:IsPaused) { Write-Log "Monitoring paused."; $script:UI.StatusBar.Text="Paused." } else { Write-Log "Monitoring resumed."; Invoke-CheckAllNow }
        $script:StateDirty=$true; Update-Dashboard
    })
    $mExit.Add_Click({ $script:UI.Timer.Stop(); $script:UI.Tray.Visible=$false; $script:UI.Tray.Dispose(); $script:UI.Form.Tag="ExitRequested"; $script:UI.Form.Close(); [System.Windows.Forms.Application]::Exit() })

    $btnOpenCfg.Add_Click({ try { Start-Process explorer.exe -ArgumentList "`"$($script:ConfigDir)`"" } catch { Write-Log "Could not open config folder: $($_.Exception.Message)" } })

    $script:UI.BtnBootInstall.Add_Click({
        if (-not (Test-CanInstall)) {
            [System.Windows.Forms.MessageBox]::Show("This script is running from a pasted/typed console session, so it has no file to install.`r`n`r`nSave it first, for example as C:\Watchdog\Watchdog.ps1, then run that file (right-click - Run with PowerShell) and click Install again.","Save the script first","OK","Warning")|Out-Null
            return
        }
        # Make sure current settings are on disk first, so the headless instance has them.
        Apply-EmailFromUI; [void](Save-AppConfig)
        if (Install-BootTask) {
            Switch-ToViewer
            [System.Windows.Forms.MessageBox]::Show("Installed and started.`r`n`r`nThe script was copied to $($script:DeployedPs1) and a scheduled task now runs it as SYSTEM at every Windows startup - no password needed, and it keeps working even if your account password changes later.`r`n`r`nIt runs headless (no tray icon) in that mode - alerts, restarts, cert checks and the heartbeat all work. Edit settings in this GUI and Save; the background copy reloads them.`r`n`r`nThis window now shows a live view of it. You can leave it open or close it.","Startup task","OK","Information")|Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show("Could not create the startup task. See the Log tab (and $($script:ConfigDir)\install-result.txt) for the exact error.","Startup task","OK","Warning")|Out-Null
        }
        Update-BootStatus
    })
    $script:UI.BtnBootRemove.Add_Click({
        if (Remove-BootTask) { [System.Windows.Forms.MessageBox]::Show("Startup task removed.","Startup task","OK","Information")|Out-Null }
        else { [System.Windows.Forms.MessageBox]::Show("Could not remove the startup task (it may not exist, or admin rights were declined).","Startup task","OK","Warning")|Out-Null }
        Update-BootStatus
    })

    $script:UI.BtnExport.Add_Click({
        Apply-EmailFromUI
        $sfd = New-Object System.Windows.Forms.SaveFileDialog
        $sfd.Filter = "Watchdog config (*.json)|*.json"; $sfd.FileName = "Watchdog-config.json"
        if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            if (Export-ConfigToFile -Path $sfd.FileName) {
                [System.Windows.Forms.MessageBox]::Show("Exported.`r`n`r`nCopy this file (and Watchdog.ps1) to each other machine, use Import Config there, re-enter passwords, and Save.","Export","OK","Information")|Out-Null
            } else { [System.Windows.Forms.MessageBox]::Show("Export failed - see the Log tab.","Export","OK","Warning")|Out-Null }
        }
    })
    $script:UI.BtnImport.Add_Click({
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Filter = "Watchdog config (*.json)|*.json|All files (*.*)|*.*"
        if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            if (Import-ConfigFromFile -Path $ofd.FileName) {
                Refresh-SettingsUI; Update-Dashboard
                [System.Windows.Forms.MessageBox]::Show("Imported $($script:Items.Count) item(s).`r`n`r`nNow re-enter your SMTP password (and any guest passwords in VM items), then click Save Settings.","Import","OK","Information")|Out-Null
            } else { [System.Windows.Forms.MessageBox]::Show("Import failed - see the Log tab.","Import","OK","Warning")|Out-Null }
        }
    })

    # Only the X button goes to the tray. Refusing to close at any other time would hold up a
    # Windows shutdown or restart.
    $form.Add_FormClosing({ param($eSender,$e)
        if ($script:UI.Form.Tag -ne "ExitRequested" -and $script:General.MinimizeToTrayOnClose -and $e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) { $e.Cancel=$true; $script:UI.Form.Hide() }
    })
    # Config changes made elsewhere are picked up by Sync-FilesFromDisk on the timer.
    $form.Add_VisibleChanged({ $script:UiDirty = $true })
    $tabs.Add_SelectedIndexChanged({ param($s,$e) if ($s.SelectedTab -and $s.SelectedTab.Text -like '*Log*') { Reload-LogView } })

    # Keyboard shortcuts. KeyPreview lets the form see keys before the focused control,
    # so these work wherever you are on the Monitored items tab.
    $form.KeyPreview = $true
    $form.Add_KeyDown({
        param($sender,$e)
        if ($e.Control -and $e.KeyCode -eq [System.Windows.Forms.Keys]::N) {
            $e.SuppressKeyPress = $true; $script:UI.BtnAdd.PerformClick()
        } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::F5) {
            $e.SuppressKeyPress = $true
            if ($script:UI.BtnCheck -and $script:UI.BtnCheck.Enabled) { $script:UI.BtnCheck.PerformClick() }
        } elseif ($e.Control -and $e.KeyCode -eq [System.Windows.Forms.Keys]::F) {
            $e.SuppressKeyPress = $true
            if ($script:UI.TxtFilter) { $script:UI.TxtFilter.Focus() }
        }
    })

    $form.Add_Shown({
        if ($script:UI.Pill) { Set-RoundedRegion -Control $script:UI.Pill -Radius 14 }
        Update-Dashboard
        Update-BootStatus
        if ($script:General.StartMinimized) { $script:UI.Form.Hide() }
        if ($script:IsPrimaryInstance) {
            Request-CheckAll
            Write-Log "Watchdog started (watching $($script:Items.Count) item(s))."
        } else {
            Write-Log "Another Watchdog instance is already monitoring (likely the startup task) - this window is a live view. Checks and alerts are run by that instance."
        }
        $script:UI.Timer.Start()
    })
}

# ==================================================================
#  Main
# ==================================================================
if ($InstallTask) {
    Invoke-TaskInstall
    exit
} elseif ($Cleanup) {
    Load-AppConfig
    Invoke-Cleanup
    exit
} elseif ($Headless) {
    # If a window is monitoring right now, wait for it to finish instead of giving up: that
    # way closing the window can never leave the server unwatched.
    if (-not (Test-AcquireMonitorLock)) {
        Write-Log "Another Watchdog instance is already monitoring - the background task is standing by."
        do { Start-Sleep -Seconds 5 } until (Test-AcquireMonitorLock)
    }
    Load-AppConfig; Import-RuntimeState; Import-History
    Start-HeadlessLoop          # blocks forever; ended when the task is stopped
} else {
    Initialize-Icons
    Test-AcquireMonitorLock | Out-Null   # the window always opens; it only monitors if nothing else is
    Load-AppConfig; Import-RuntimeState; Import-History
    # Upgrade from the old registry-based start at login.
    if ($script:General.RunAtStartup -and (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Watchdog' -ErrorAction SilentlyContinue)) { Set-StartupRegistration -Enable $true }
    Build-MainWindow
    [System.Windows.Forms.Application]::Run($script:UI.Form)
    Save-RuntimeState -Force
    Stop-WebServer
    try { $script:UI.Tray.Visible = $false; $script:UI.Tray.Dispose() } catch { }
    if ($script:IsPrimaryInstance -and $script:MonitorMutex) { try { $script:MonitorMutex.ReleaseMutex() } catch { } }
    [Environment]::Exit(0)      # don't linger if a check is still waiting on something slow
}
