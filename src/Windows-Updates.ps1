<#
.SYNOPSIS
    Windows Updates - Check, install, hide and undo Windows updates, and see what went wrong, in plain words.

.DESCRIPTION
    PowerShell/WPF tool for checking, installing, hiding and undoing Windows updates.

    Uses the Windows Update Agent that Windows itself uses (the Microsoft.Update.Session COM API):
      - Updates: Check now lists what Windows Update has for this PC (title, KB, kind, size, optional or
        not). Tick the ones you want and click Install: they are downloaded and installed, with progress.
      - Hidden: updates you've hidden, so Windows doesn't offer them; unhide them here.
      - History: everything Windows Update installed or tried to, with why a failed one failed, in plain
        words. Uninstall removes an update by its KB number (Windows' own wusa.exe), after asking.
      - Settings: pause updates for 1 to 5 weeks (as Settings > Windows Update does), resume them,
        Repair Windows Update (after asking), and the look.

    Checking and History need no admin. Installing, hiding, pausing, uninstalling and Repair do: each
    starts a second copy of this script, elevated (Windows asks once for that action), which does just
    that one job and reports back through a status file. The window never runs as admin itself.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Builds\               "Windows Updates v<version>\" release folders, their zips and
                                        "Windows Updates.lnk", made by Build.cmd (no exe)
    Settings and the log: %APPDATA%\Windows Updates

    -Demo shows made-up updates and history and pretends to install, hide, pause and repair, so you can try
    everything without touching Windows Update. Its settings live in a temporary folder.

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Not used')]
[CmdletBinding()]
param(
    [switch]$Demo,
    # Internal: the elevated copy that installs, hides, pauses, uninstalls or repairs is started with the
    # path of a job file (written by the window, in the data folder).
    [string]$Worker
)

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Windows Updates v<version>".
$script:AppName     = 'Windows Updates'
$script:AppVersion  = '1.01'
$script:Description = 'PowerShell/WPF tool for checking, installing, hiding and undoing Windows updates'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Windows-Updates'
$script:IsPrivate   = $false   # private tools keep their data in <project>\Data, inside the vault
$script:AppId       = 'jason4bury.Windows-Updates'   # taskbar ID; the shortcut made by New-WindowsUpdatesShortcut.ps1 uses the same one

# The colours of the Windows flag, fixed at build time (no colour setting in the app). tools\Make-Icon.ps1
# draws the icon in the same four. Blue is the main colour; the header band is the deeper Windows blue.
$script:FlagBlue   = '#00A4EF'
$script:FlagRed    = '#F25022'
$script:FlagGreen  = '#7FBA00'
$script:FlagYellow = '#FFB900'
$script:HeaderBlue = '#0078D4'

$script:UpdateMarks = '(Pause|Resume|Repair)'   # (for the log only)

# ---------------------------------------------------------------------------
#  The elevated worker: one job (install, hide, unhide, pause, resume, repair
#  or uninstall), then it exits. It never shows a window. The window reads its
#  status file to show the progress.
# ---------------------------------------------------------------------------
function Invoke-UpdateWorker {
    param([Parameter(Mandatory)][string]$JobPath)
    $job = Get-Content -LiteralPath $JobPath -Raw -Encoding UTF8 | ConvertFrom-Json
    # Percent is the whole job. For install and hide, Current/Total/Title say which update it's on;
    # for install, Phase (Downloading or Installing), ItemPercent (that update, -1 when Windows doesn't say)
    # and BytesDone/BytesTotal (its download, when Windows says). Indeterminate: no percentage to show.
    $state = [ordered]@{ State = 'running'; Step = 'Starting'; Percent = 0; Indeterminate = $false; Current = 0; Total = 0; Title = ''; Phase = ''
                         ItemPercent = -1; BytesDone = 0; BytesTotal = 0; Results = @(); Reboot = $false; Message = ''; Tone = 'Good' }
    $log = {
        param([string]$Text)
        try { Add-Content -LiteralPath ([string]$job.Log) -Value ('{0}  [admin] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 } catch { Write-Verbose 'no log' }
    }
    $save = {
        # Written to a .tmp file and moved into place, so the window never reads half a file.
        $tmp = "$($job.Status).tmp"
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject ([pscustomobject]$state) -Depth 5), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination ([string]$job.Status) -Force
    }
    $stopAsked = { [bool]($job.Cancel -and (Test-Path -LiteralPath ([string]$job.Cancel))) }
    $demo = [bool]$job.Demo
    $guid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    $results = New-Object System.Collections.Generic.List[object]
    & $log "Started: $($job.Action)$(if ($demo) { ' (demo: nothing is changed)' })"
    & $save
    try {
        switch ([string]$job.Action) {
            { $_ -in 'install', 'hide', 'unhide' } {
                $ids = @($job.Ids | Where-Object { "$_" -match $guid })
                if (-not $ids.Count) { throw 'No updates were named.' }
                $titles = @{}; $sizes = @{}
                foreach ($t in @($job.Titles)) { if ($t.Id) { $titles[[string]$t.Id] = [string]$t.Title; $sizes[[string]$t.Id] = [double]$t.Bytes } }
                $found = @{}
                $state.Total = $ids.Count
                # Download and install with Windows Update's own progress: BeginDownload and BeginInstall need
                # callback objects (these do nothing; the progress is read from the job every moment instead).
                $async = $false
                if (-not $demo -and $job.Action -eq 'install') {
                    try {
                        if (-not ('WuProgress.Callback' -as [type])) {
                            $cbi = 'void Invoke([MarshalAs(UnmanagedType.IUnknown)] object job, [MarshalAs(UnmanagedType.IUnknown)] object args);'
                            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace WuProgress {
    [ComImport, Guid("8C3F1CDD-6173-4591-AEBD-A56A53CA77C1"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IDownloadProgressChangedCallback { $cbi }
    [ComImport, Guid("77254866-9F5B-4C8E-B9E2-C77A8530D64B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IDownloadCompletedCallback { $cbi }
    [ComImport, Guid("E01402D5-F8DA-43BA-A012-38894BD048F1"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IInstallationProgressChangedCallback { $cbi }
    [ComImport, Guid("45F4F6F3-D602-4F98-9A8A-3EFA152AD2D3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IInstallationCompletedCallback { $cbi }
    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    public class Callback : IDownloadProgressChangedCallback, IDownloadCompletedCallback, IInstallationProgressChangedCallback, IInstallationCompletedCallback {
        public void Invoke(object job, object args) { }
    }
}
"@
                        }
                        $callback = New-Object WuProgress.Callback
                        $async = $true
                    } catch { & $log "No step-by-step progress (the bar moves without a percentage): $($_.Exception.Message)" }
                }
                if (-not $demo) {
                    $state.Step = 'Finding the updates'; $state.Indeterminate = $true; & $save
                    $session = New-Object -ComObject Microsoft.Update.Session
                    $session.ClientApplicationID = 'Windows Updates'
                    $searcher = $session.CreateUpdateSearcher()
                    $criteria = ($ids | ForEach-Object { "UpdateID='$_'" }) -join ' or '
                    foreach ($u in $searcher.Search($criteria).Updates) { $found[[string]$u.Identity.UpdateID] = $u }
                }
                $state.Indeterminate = $false
                $n = 0
                $part = 100.0 / $ids.Count
                # This update's share of the whole: Percent = where the update before it ended, plus its own part.
                $setItem = {
                    param([string]$Phase, [double]$Item, [double]$Done, [double]$Total)
                    $state.Phase = $Phase
                    $state.ItemPercent = [int][Math]::Max(0, [Math]::Min(100, $Item))
                    $state.BytesDone = $Done; $state.BytesTotal = $Total
                    # Downloading is the first half of an update's share, installing the second.
                    $half = if ($Phase -eq 'Installing') { 50 + $Item / 2 } else { $Item / 2 }
                    $state.Percent = [int][Math]::Min(100, ($n - 1) * $part + $part * $half / 100)
                    & $save
                }
                foreach ($id in $ids) {
                    if (& $stopAsked) { & $log 'Stopped when asked.'; $state.Message = 'Stopped when asked.'; break }
                    $n++
                    $title = if ($titles.ContainsKey($id)) { $titles[$id] } else { $id }
                    $r = [ordered]@{ Id = $id; Title = $title; Ok = $false; Code = 0; Text = '' }
                    $u = if ($demo) { $null } else { $found[$id] }
                    $state.Current = $n; $state.Title = $title; $state.Phase = ''; $state.ItemPercent = -1; $state.BytesDone = 0; $state.BytesTotal = 0
                    if (-not $demo -and -not $u) { $r.Text = 'Windows Update no longer offers it.'; $results.Add($r); continue }
                    if (-not $demo) { $title = [string]$u.Title; $r.Title = $title; $state.Title = $title }
                    if ($job.Action -ne 'install') {
                        $state.Step = "$(if ($job.Action -eq 'hide') { 'Hiding' } else { 'Unhiding' }) $n of $($ids.Count): $title"; & $save
                        if (-not $demo) { $u.IsHidden = ($job.Action -eq 'hide') } else { Start-Sleep -Milliseconds 400 }
                        $r.Ok = $true; $r.Text = if ($job.Action -eq 'hide') { 'Hidden' } else { 'Unhidden' }
                        & $log "$($r.Text): $title"
                        $results.Add($r); $state.Percent = [int]($n * $part); & $save; continue
                    }
                    # Install: download it (if it isn't already), then install it, one update at a time,
                    # so the progress and the result are known for each one.
                    $state.Step = "Downloading $n of $($ids.Count): $title"
                    & $setItem 'Downloading' 0 0 ($(if ($demo) { $sizes[$id] } else { 0 }))
                    try {
                        if ($demo) {
                            # Pretend: fetch a part of its size (as Windows often does), bit by bit.
                            $total = [Math]::Max(8e6, $sizes[$id] * 0.35)
                            for ($k = 1; $k -le 16; $k++) { Start-Sleep -Milliseconds 160; & $setItem 'Downloading' ($k * 100 / 16) ($total * $k / 16) $total }
                        } else {
                            $coll = New-Object -ComObject Microsoft.Update.UpdateColl
                            if (-not $u.EulaAccepted) { $u.AcceptEula() }   # as Settings > Windows Update does
                            [void]$coll.Add($u)
                            if (-not $u.IsDownloaded) {
                                $d = $session.CreateUpdateDownloader(); $d.Updates = $coll
                                $dr = $null; $dj = $null
                                if ($async) {
                                    try {
                                        $dj = $d.BeginDownload($callback, $callback, $null)
                                        while (-not $dj.IsCompleted) {
                                            $p = $dj.GetProgress()
                                            & $setItem 'Downloading' ([double]$p.PercentComplete) ([double]$p.TotalBytesDownloaded) ([double]$p.TotalBytesToDownload)
                                            Start-Sleep -Milliseconds 400
                                        }
                                        $dr = $d.EndDownload($dj)
                                    } catch {
                                        if ($dj) { throw }
                                        # It wouldn't start this way: the plain way, with a bar that just moves.
                                        & $log "Downloading without a percentage: $($_.Exception.Message)"
                                        $async = $false
                                    }
                                }
                                if (-not $dr) { $state.ItemPercent = -1; & $save; $dr = $d.Download() }
                                if ($dr.ResultCode -notin 2, 3 -and -not $u.IsDownloaded) { $r.Code = [int]$dr.HResult; throw "download failed (result $($dr.ResultCode))" }
                            }
                        }
                        $state.Step = "Installing $n of $($ids.Count): $title"
                        & $setItem 'Installing' 0 $state.BytesTotal $state.BytesTotal
                        if ($demo) {
                            for ($k = 1; $k -le 10; $k++) { Start-Sleep -Milliseconds 130; & $setItem 'Installing' ($k * 10) $state.BytesTotal $state.BytesTotal }
                            $r.Ok = $true; $r.Text = 'Installed'; $state.Reboot = $true
                        } else {
                            $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
                            $inst.AllowSourcePrompts = $false
                            $ir = $null; $ij = $null
                            if ($async) {
                                try {
                                    $ij = $inst.BeginInstall($callback, $callback, $null)
                                    while (-not $ij.IsCompleted) {
                                        $p = $ij.GetProgress()
                                        & $setItem 'Installing' ([double]$p.CurrentUpdatePercentComplete) $state.BytesTotal $state.BytesTotal
                                        Start-Sleep -Milliseconds 400
                                    }
                                    $ir = $inst.EndInstall($ij)
                                } catch {
                                    if ($ij) { throw }
                                    & $log "Installing without a percentage: $($_.Exception.Message)"
                                    $async = $false
                                }
                            }
                            if (-not $ir) { $state.ItemPercent = -1; & $save; $ir = $inst.Install() }
                            $ur = $ir.GetUpdateResult(0)
                            $r.Code = [int]$ur.HResult
                            $r.Ok = $ur.ResultCode -in 2, 3
                            $r.Text = switch ([int]$ur.ResultCode) { 2 { 'Installed' } 3 { 'Installed, with some errors' } 4 { 'Failed' } 5 { 'Cancelled' } default { "Result $($ur.ResultCode)" } }
                            if ($ir.RebootRequired -or $ur.RebootRequired) { $state.Reboot = $true }
                        }
                    } catch {
                        $r.Ok = $false
                        if (-not $r.Code) { $r.Code = [int]$_.Exception.HResult }
                        $r.Text = "Failed: $($_.Exception.Message)"
                    }
                    & $log ("{0}: {1} (0x{2:X8})" -f $r.Text, $title, $r.Code)
                    $results.Add($r); $state.Percent = [int]($n * $part); & $save
                }
            }
            'pause' {
                $weeks = [int]$job.Weeks
                if ($weeks -lt 1 -or $weeks -gt 5) { throw 'Pause is 1 to 5 weeks.' }
                $start = (Get-Date).ToUniversalTime(); $end = $start.AddDays(7 * $weeks)
                $fmt = 'yyyy-MM-ddTHH:mm:ssZ'
                $state.Step = "Pausing updates for $weeks week$(if ($weeks -gt 1) { 's' })"; $state.Indeterminate = $true; & $save
                # The same values Settings > Windows Update > Pause updates writes.
                $key = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
                $values = [ordered]@{
                    PauseUpdatesStartTime = $start.ToString($fmt); PauseUpdatesExpiryTime = $end.ToString($fmt)
                    PauseFeatureUpdatesStartTime = $start.ToString($fmt); PauseFeatureUpdatesEndTime = $end.ToString($fmt)
                    PauseQualityUpdatesStartTime = $start.ToString($fmt); PauseQualityUpdatesEndTime = $end.ToString($fmt)
                }
                if (-not $demo) {
                    if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
                    foreach ($k in $values.Keys) { New-ItemProperty -LiteralPath $key -Name $k -Value $values[$k] -PropertyType String -Force | Out-Null }
                } else { Start-Sleep -Milliseconds 600 }
                $state.Message = "Updates are paused until $($end.ToLocalTime().ToString('dddd d MMMM yyyy'))."
                & $log $state.Message
                $results.Add([ordered]@{ Id = ''; Title = 'Pause'; Ok = $true; Code = 0; Text = $state.Message })
            }
            'resume' {
                $state.Step = 'Resuming updates'; $state.Indeterminate = $true; & $save
                $key = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
                if (-not $demo -and (Test-Path -LiteralPath $key)) {
                    foreach ($k in 'PauseUpdatesStartTime', 'PauseUpdatesExpiryTime', 'PauseFeatureUpdatesStartTime', 'PauseFeatureUpdatesEndTime', 'PauseQualityUpdatesStartTime', 'PauseQualityUpdatesEndTime') {
                        Remove-ItemProperty -LiteralPath $key -Name $k -ErrorAction SilentlyContinue
                    }
                } elseif ($demo) { Start-Sleep -Milliseconds 600 }
                $state.Message = 'Updates are no longer paused.'
                & $log $state.Message
                $results.Add([ordered]@{ Id = ''; Title = 'Resume'; Ok = $true; Code = 0; Text = $state.Message })
            }
            'uninstall' {
                $kb = [string]$job.Kb
                if ($kb -notmatch '^\d{4,8}$') { throw "That isn't a KB number: $kb" }
                $state.Step = "Uninstalling KB$kb (Windows' own update remover)"; $state.Indeterminate = $true; & $save
                $code = 0
                if ($demo) { Start-Sleep -Milliseconds 1500 }
                else {
                    $wusa = Join-Path $env:SystemRoot 'System32\wusa.exe'
                    $p = Start-Process -FilePath $wusa -ArgumentList @("/uninstall", "/kb:$kb", '/norestart') -Wait -PassThru
                    $code = [int]$p.ExitCode
                }
                $r = [ordered]@{ Id = ''; Title = "KB$kb"; Ok = $false; Code = $code; Text = '' }
                # wusa's exit code, as hex (so the codes read as Windows documents them).
                $notThisWay = "KB$kb can't be removed this way. Try Settings > Windows Update > Update history > Uninstall updates."
                switch ('0x{0:X8}' -f $code) {
                    '0x00000000' { $r.Ok = $true; $r.Text = "KB$kb was uninstalled." }
                    '0x00000BC2' { $r.Ok = $true; $r.Text = "KB$kb was uninstalled. Restart to finish."; $state.Reboot = $true }   # 3010
                    '0x00240006' { $r.Text = "KB$kb isn't installed (it may have been replaced by a newer update)." }
                    '0x00240007' { $r.Text = "KB$kb isn't installed (it may have been replaced by a newer update)." }
                    '0x000004C7' { $r.Text = 'Cancelled: nothing was removed.' }                                                  # 1223
                    '0x800704C7' { $r.Text = 'Cancelled: nothing was removed.' }
                    '0x80240017' { $r.Text = "KB$kb doesn't apply to this PC." }
                    '0x00000057' { $r.Text = $notThisWay }                                                                       # 87
                    '0x80070057' { $r.Text = $notThisWay }
                    '0x800F0825' { $r.Text = "KB$kb is a permanent part of Windows now and can't be removed." }
                    default { $r.Text = ('Windows'' update remover stopped with code {0} (0x{0:X8}).' -f $code) }
                }
                $state.Message = $r.Text
                & $log $r.Text
                $results.Add($r)
            }
            'repair' {
                # Stop the services, rename the download and signature-cache folders (kept, with the date on
                # their names), start the services again. Windows makes both folders afresh.
                $services = 'wuauserv', 'bits', 'cryptsvc'
                $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
                $folders = @((Join-Path $env:SystemRoot 'SoftwareDistribution'), (Join-Path $env:SystemRoot 'System32\catroot2'))
                $notes = New-Object System.Collections.Generic.List[string]
                $state.Step = 'Stopping Windows Update, BITS and Cryptographic Services'; $state.Percent = 10; $state.Current = 1; $state.Total = 3; & $save
                if (-not $demo) {
                    for ($try = 1; $try -le 3; $try++) {
                        foreach ($s in $services) { try { Stop-Service -Name $s -Force -ErrorAction Stop } catch { & $log "Couldn't stop ${s}: $($_.Exception.Message)" } }
                        Start-Sleep -Seconds 2
                        if (@($services | Where-Object { (Get-Service -Name $_).Status -ne 'Stopped' }).Count -eq 0) { break }
                    }
                } else { Start-Sleep -Milliseconds 800 }
                $state.Percent = 40
                foreach ($f in $folders) {
                    $state.Step = "Renaming $f"; $state.Current = 2; & $save
                    $new = "$f.old-$stamp"
                    if ($demo) { Start-Sleep -Milliseconds 500; $notes.Add("Renamed $f to $(Split-Path -Leaf $new)."); continue }
                    if (-not (Test-Path -LiteralPath $f)) { $notes.Add("$f wasn't there (Windows makes it again)."); continue }
                    try { Rename-Item -LiteralPath $f -NewName (Split-Path -Leaf $new) -ErrorAction Stop; $notes.Add("Renamed $f to $(Split-Path -Leaf $new).") }
                    catch { $notes.Add("Couldn't rename $f ($($_.Exception.Message))."); $state.Tone = 'Warn' }
                }
                $state.Step = 'Starting the services again'; $state.Percent = 80; $state.Current = 3; & $save
                if (-not $demo) {
                    foreach ($s in 'cryptsvc', 'bits', 'wuauserv') { try { Start-Service -Name $s -ErrorAction Stop } catch { $notes.Add("Couldn't start ${s}: $($_.Exception.Message)"); $state.Tone = 'Warn' } }
                } else { Start-Sleep -Milliseconds 600 }
                $state.Message = ($notes -join ' ')
                foreach ($line in $notes) { & $log $line }
                $results.Add([ordered]@{ Id = ''; Title = 'Repair'; Ok = ($state.Tone -eq 'Good'); Code = 0; Text = $state.Message })
            }
            default { throw "Unknown job: $($job.Action)" }
        }
        $state.State = 'done'
    } catch {
        $state.State = 'failed'; $state.Tone = 'Bad'
        $state.Message = $_.Exception.Message
        & $log "Failed: $($_.Exception.Message)"
    }
    $state.Results = @($results | ForEach-Object { [pscustomobject]$_ })
    $state.Percent = 100
    & $save
    & $log "Finished: $($job.Action) ($($state.State))"
}

if ($Worker) {
    Invoke-UpdateWorker -JobPath $Worker
    return
}

# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    if ($Demo) { $argList += '-Demo' }
    Start-Process -FilePath $ps -ArgumentList $argList
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
try {
    Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
    [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
} catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tools: %APPDATA%\<App Name>. Never inside Source\ or a release folder. WU_DATA_DIR overrides
       it (for tests); -Demo uses a temporary folder so your own settings are never touched. #>
    if ($env:WU_DATA_DIR) { return $env:WU_DATA_DIR }
    if ($Demo) { return (Join-Path $env:TEMP "$($script:AppName) demo") }
    return (Join-Path $env:APPDATA $script:AppName)
}
$script:DataDir  = Get-DataDir
$script:DemoMode = [bool]$Demo
if ($script:DemoMode -and -not $env:WU_DATA_DIR -and (Test-Path -LiteralPath $script:DataDir)) { Remove-Item -LiteralPath $script:DataDir -Recurse -Force }   # a fresh demo every time (only the demo's own temporary folder)
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogPath      = Join-Path $script:DataDir "$($script:AppName).log"
$script:JobsDir      = Join-Path $script:DataDir 'jobs'
foreach ($d in $script:DataDir, $script:JobsDir) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
# Old job and status files (only the app's own, in its own jobs folder).
Get-ChildItem -LiteralPath $script:JobsDir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-2) } | Remove-Item -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
#  The rows (C#, so ticking a row updates the window) and the error codes in
#  plain words.
# ---------------------------------------------------------------------------
if (-not ('WinUpd.Row' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;

namespace WinUpd {
    /// <summary>One update that Windows Update offers (or one that is hidden).</summary>
    public class Row : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        bool ticked;
        public Row() { Id = ""; Title = ""; Kb = ""; Category = ""; Kind = "Update"; KindText = "Update"; KindColour = "#00A4EF"; Importance = ""; SizeText = ""; Extra = ""; Info = ""; Description = ""; }
        public bool Ticked { get { return ticked; } set { if (ticked != value) { ticked = value; if (PropertyChanged != null) PropertyChanged(this, new PropertyChangedEventArgs("Ticked")); } } }
        public string Id { get; set; }
        public string Title { get; set; }
        public string Kb { get; set; }
        public string Category { get; set; }
        public string Kind { get; set; }         // Security, Definitions, Driver, Optional or Update
        public string KindText { get; set; }
        public string KindColour { get; set; }
        public string Importance { get; set; }   // Important, Recommended or Optional
        public double Bytes { get; set; }
        public string SizeText { get; set; }
        public bool Downloaded { get; set; }
        public bool Optional { get; set; }
        public string Extra { get; set; }        // after the KB link: the classification, Downloaded ...
        public string Description { get; set; }
        public string Info { get; set; }         // the hover box
        public bool HasKb { get { return Kb != ""; } }
        public string KbText { get { return Kb == "" ? "" : "KB" + Kb; } }
        public string KbUrl { get { return Kb == "" ? "https://support.microsoft.com/" : "https://support.microsoft.com/help/" + Kb; } }
        public string SearchText { get { return (Title + " " + KbText + " " + Category + " " + KindText + " " + Importance).ToLowerInvariant(); } }
    }

    /// <summary>One entry in Windows Update's history.</summary>
    public class HistoryRow {
        public HistoryRow() { WhenText = ""; Title = ""; Kb = ""; Operation = ""; Result = ""; Tone = "Good"; Reason = ""; CodeText = ""; Kind = "Update"; KindColour = "#00A4EF"; UpdateId = ""; Info = ""; }
        public DateTime When { get; set; }
        public string WhenText { get; set; }
        public string Title { get; set; }
        public string Kb { get; set; }
        public string Operation { get; set; }    // Installed or Uninstalled
        public string Result { get; set; }       // Succeeded, Failed ...
        public string Tone { get; set; }         // Good, Warn or Bad
        public string Reason { get; set; }       // why it failed, in plain words
        public string CodeText { get; set; }
        public string Kind { get; set; }
        public string KindColour { get; set; }
        public string UpdateId { get; set; }
        public bool CanUninstall { get; set; }
        public bool IsDefinition { get { return Kind == "Definitions"; } }
        public bool Failed { get { return Tone == "Bad"; } }
        public bool HasReason { get { return Reason != ""; } }
        public bool HasKb { get { return Kb != ""; } }
        public string KbText { get { return Kb == "" ? "" : "KB" + Kb; } }
        public string KbUrl { get { return Kb == "" ? "https://support.microsoft.com/" : "https://support.microsoft.com/help/" + Kb; } }
        public string Info { get; set; }
        public string SearchText { get { return (Title + " " + KbText + " " + Result + " " + Reason + " " + CodeText + " " + WhenText).ToLowerInvariant(); } }
    }

    public static class Text {
        /// <summary>A size such as 86 MB (the decimal units Windows Update's own sizes use).</summary>
        public static string Size(double bytes) {
            if (bytes <= 0) return "";
            string[] u = { "bytes", "KB", "MB", "GB" };
            int i = 0;
            while (bytes >= 1000 && i < 3) { bytes /= 1000; i++; }
            if (i == 0) return ((long)bytes).ToString(CultureInfo.InvariantCulture) + " bytes";
            return bytes.ToString(bytes >= 100 ? "0" : bytes >= 10 ? "0" : "0.0", CultureInfo.InvariantCulture) + " " + u[i];
        }
        /// <summary>"Today 21:14", "Yesterday 08:02" or "Wed 24 Dec 2026 10:00" (local time).</summary>
        public static string When(DateTime local, DateTime now) {
            if (local == DateTime.MinValue || local.Year < 2000) return "never";
            string time = local.ToString("HH:mm", CultureInfo.InvariantCulture);
            if (local.Date == now.Date) return "Today " + time;
            if (local.Date == now.Date.AddDays(-1)) return "Yesterday " + time;
            return local.ToString(local.Year == now.Year ? "ddd d MMM" : "ddd d MMM yyyy", CultureInfo.InvariantCulture) + " " + time;
        }
        public static string Plural(int n, string one, string many) { return n == 1 ? "1 " + one : n.ToString("N0", CultureInfo.InvariantCulture) + " " + many; }
        public static uint Code(int hresult) { return unchecked((uint)hresult); }
        public static string Hex(int hresult) { return "0x" + unchecked((uint)hresult).ToString("X8", CultureInfo.InvariantCulture); }
    }

    /// <summary>Windows Update's error codes in plain words.</summary>
    public static class Plain {
        static readonly Dictionary<uint, string> Map = new Dictionary<uint, string> {
            { 0x80070005, "Windows was refused access (permission denied). Try again; if it keeps happening, use Repair (Settings tab)." },
            { 0x80070002, "Some of the update's files were missing. Use Repair (Settings tab), then try again." },
            { 0x80070003, "Some of the update's files were missing. Use Repair (Settings tab), then try again." },
            { 0x8007000D, "The downloaded update was damaged. Use Repair (Settings tab), then try again." },
            { 0x80070020, "A file it needed was in use by another program (often antivirus). Restart, then try again." },
            { 0x80070070, "There wasn't enough free disk space." },
            { 0x80070027, "There wasn't enough free disk space." },
            { 0x8007045B, "Windows was shutting down while it installed. Try again." },
            { 0x800705B4, "It took too long and timed out. Try again." },
            { 0x80070643, "The update's own installer reported an error (common with .NET and Defender updates). Restart and try again." },
            { 0x80070652, "Another installation was already running. Try again once it's finished." },
            { 0x80070BC9, "A restart is needed before this can install. Restart, then try again." },
            { 0x80070BC2, "It's installed; a restart finishes it." },
            { 0x80070422, "The Windows Update service is turned off. In Services (services.msc), set Windows Update to Manual." },
            { 0x80070057, "Windows said the request wasn't valid for this update." },
            { 0x8007001F, "A device didn't respond as expected (common with drivers). Restart and try again, or get the driver from its maker." },
            { 0x800704C7, "It was cancelled." },
            { 0x800F0922, "It couldn't finish: often the small System Reserved partition is full, or a VPN was connected. Disconnect any VPN, restart and try again." },
            { 0x800F081F, "Windows couldn't find files it needed to install this. Use Repair (Settings tab), then try again." },
            { 0x800F0906, "Windows couldn't download files it needed to install this. Check the internet connection and try again." },
            { 0x800F0907, "Windows couldn't get files it needed to install this (a policy may block it)." },
            { 0x800F0831, "An earlier update it builds on is missing or damaged. Use Repair (Settings tab), then try again." },
            { 0x800F0823, "It needs a newer servicing stack update first. Install the other updates, restart, then try again." },
            { 0x800F0988, "Windows' component store needs a clean-up. Run DISM /Online /Cleanup-Image /StartComponentCleanup (as admin), then try again." },
            { 0x800F020B, "The device this driver is for isn't connected." },
            { 0x80073712, "Windows' store of system components is damaged. Run DISM /Online /Cleanup-Image /RestoreHealth (as admin), then try again." },
            { 0x8007371B, "Something it depends on is missing. Install the other updates first, restart, then try again." },
            { 0x80240017, "It doesn't apply to this PC." },
            { 0x8024000B, "It was cancelled." },
            { 0x8024001E, "Windows Update was stopping (perhaps the PC was shutting down). Try again." },
            { 0x80240016, "Another update was already being installed. Try again once it's finished." },
            { 0x80240020, "It needs someone to be signed in at the PC." },
            { 0x80240022, "None of the updates could be installed." },
            { 0x80240034, "The download failed. Try again; if it keeps happening, use Repair (Settings tab)." },
            { 0x8024200B, "It failed while installing (often a driver). Restart and try again." },
            { 0x8024200D, "The download wasn't complete. Try again." },
            { 0x80242016, "It failed while Windows restarted to finish it." },
            { 0x80246007, "It hadn't been downloaded. Try again." },
            { 0x80246008, "The background download service (BITS) couldn't download it. Use Repair (Settings tab), then try again." },
            { 0x80248007, "Windows Update's own records are missing or damaged. Use Repair (Settings tab)." },
            { 0x8024402C, "The update server's name couldn't be found. Check the internet connection (and any proxy)." },
            { 0x80072EE7, "The update server's name couldn't be found. Check the internet connection (and any proxy)." },
            { 0x8024401C, "Talking to the update server timed out. Check the internet connection and try again." },
            { 0x8024402F, "Talking to the update server timed out. Check the internet connection and try again." },
            { 0x80072EE2, "Talking to the update server timed out. Check the internet connection and try again." },
            { 0x80072EFD, "Couldn't connect to the update server. Check the internet connection." },
            { 0x80072EFE, "The connection to the update server was cut off. Try again." },
            { 0x80072F8F, "A secure connection to the update server failed: often the PC's clock or date is wrong." },
            { 0x80244022, "The update server was busy. Try again later." },
            { 0x80244017, "The update server turned the request away. Try again later." },
            { 0x80244018, "A proxy or firewall blocked the update server." },
            { 0x80244019, "The update wasn't found on the server. Check again." },
            { 0x80240438, "The update service couldn't be reached (a network block or a policy)." },
            { 0x8024002E, "Windows Update is turned off by a policy on this PC." },
        };

        public static string Of(int hresult) {
            if (hresult == 0) return "";
            uint c = unchecked((uint)hresult);
            string s;
            if (Map.TryGetValue(c, out s)) return s;
            return "Windows didn't say why (error " + Text.Hex(hresult) + "). Searching for that code online usually explains it.";
        }
        public static bool Known(int hresult) { return Map.ContainsKey(unchecked((uint)hresult)); }
    }
}
'@
}

# ---------------------------------------------------------------------------
#  Small helpers and settings
# ---------------------------------------------------------------------------
$script:Dot = [string][char]0x00B7

function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-Plural([int]$Count, [string]$One, [string]$Many) { return [WinUpd.Text]::Plural($Count, $One, $Many) }

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = [ordered]@{
        Look         = 'System'   # Light, Dark or System (the same as Windows)
        CheckOnStart = $true      # Check now when the window opens
        HideDefs     = $true      # History: leave out the virus definition updates (there are lots)
        PauseWeeks   = 1
        LastCheck    = ''         # when this app last checked (ISO, UTC)
        Tab          = 'Updates'
        Window       = ''         # where the window was last: left,top,width,height,maximised
        DemoPause    = ''         # demo only: when the pretend pause ends
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if (-not $s.Contains($p.Name)) { continue }
                if ($p.Name -in 'CheckOnStart', 'HideDefs') { $s[$p.Name] = [bool]$p.Value; continue }
                if ($p.Name -eq 'PauseWeeks') { $s.PauseWeeks = [int]$p.Value; continue }
                $s[$p.Name] = [string]$p.Value
            }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    if ($s.PauseWeeks -lt 1 -or $s.PauseWeeks -gt 5) { $s.PauseWeeks = 1 }
    if ($s.Look -notin 'Light', 'Dark', 'System') { $s.Look = 'System' }
    if ($s.Tab -notin 'Updates', 'Hidden', 'History', 'Settings') { $s.Tab = 'Updates' }
    return $s
}

function Save-AppSetting {
    try { ConvertTo-Json -InputObject ([pscustomobject]$script:Settings) -Depth 4 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8 }
    catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}
$script:Settings = Get-AppSetting

function Test-Admin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

function Get-AssetImage {
    <# A frozen image for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }   # every size of the .ico, so the taskbar and title bar get a sharp, full-size icon
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit()
    $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))
    $img.CacheOption = 'OnLoad'
    $img.EndInit(); $img.Freeze()
    return $img
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows, the default), used from the
#  next start. The colours are the Windows flag's, at the top; no colour setting.
# ---------------------------------------------------------------------------
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'Light' { return $false }
        default {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }   # no Windows look setting to read: use the light look
        }
    }
}
$script:Dark = Test-DarkLook
if ($env:WU_LOOK -eq 'Dark') { $script:Dark = $true } elseif ($env:WU_LOOK -eq 'Light') { $script:Dark = $false }   # only for tests and screenshots
function Get-Mix([string]$A, [string]$B, [double]$Part) {
    <# Colour A mixed with colour B: Part 0 is all B, 1 is all A. #>
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($A); $cb = [Windows.Media.ColorConverter]::ConvertFromString($B)
    $m = { param($x, $y) [byte][Math]::Round($x * $Part + $y * (1 - $Part)) }
    return '#{0:X2}{1:X2}{2:X2}' -f (& $m $ca.R $cb.R), (& $m $ca.G $cb.G), (& $m $ca.B $cb.B)
}
$script:Palette = if ($script:Dark) {
    @{ Page = '#0F141C'; Card = '#171E29'; Line = '#2A3444'; ScrollThumb = '#2E3A4C'; Ink = '#EEF2F7'; Soft = '#AEB8C6'; AccentInk = '#FFFFFF'
       Field = '#0C1118'; Good = '#8FD14F'; Warn = '#FFC83D'; Bad = '#FF7A59'; Ring = '#7D8899'; Accent = '#4CC2FF'; Fill = '#0078D4'; Bar = '#00A4EF'
       Select = (Get-Mix '#0078D4' '#0F141C' 0.40); Hover = (Get-Mix '#0078D4' '#0F141C' 0.16); Banner = (Get-Mix $script:FlagYellow '#171E29' 0.16)
       Scrim = '#B30A0E14'; Shadow1 = '#26000000'; Shadow2 = '#40000000'; Shadow3 = '#59000000' }
} else {
    @{ Page = '#F1F4F8'; Card = '#FFFFFF'; Line = '#D5DDE8'; ScrollThumb = '#7F8796'; Ink = '#101823'; Soft = '#4A5566'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Good = '#2F7D0A'; Warn = '#8A5A00'; Bad = '#C2361A'; Ring = '#8A93A3'; Accent = '#0067B8'; Fill = '#0067B8'; Bar = '#0078D4'
       Select = (Get-Mix '#00A4EF' '#FFFFFF' 0.22); Hover = (Get-Mix '#00A4EF' '#FFFFFF' 0.09); Banner = (Get-Mix $script:FlagYellow '#FFFFFF' 0.20)
       Scrim = '#A6E4EAF1'; Shadow1 = '#0C0B2A4A'; Shadow2 = '#140B2A4A'; Shadow3 = '#1F0B2A4A' }
}
foreach ($k in @{ Blue = $script:FlagBlue; Red = $script:FlagRed; Green = $script:FlagGreen; Yellow = $script:FlagYellow; Header = $script:HeaderBlue }.GetEnumerator()) { $script:Palette[$k.Key] = $k.Value }
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

# Each kind of update has one of the flag's colours: the stripe at the left of its row and its label.
$script:KindColours = @{ Security = $script:FlagRed; Definitions = $script:FlagGreen; Driver = $script:FlagYellow; Optional = $script:FlagYellow; Update = $script:FlagBlue }
$script:KindNames   = @{ Security = 'Security'; Definitions = 'Definitions'; Driver = 'Driver'; Optional = 'Optional'; Update = 'Update' }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('WuDwm' -as [type])) { Add-Type -Namespace '' -Name 'WuDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][WuDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...) and the shared styles in place of STYLES. #>
    $Xaml = $Xaml.Replace('STYLES', $script:Styles)
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    elseif ($script:AppIcon) { $w.Icon = $script:AppIcon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}
$script:AppIcon = Get-AssetImage 'Windows-Updates.ico'

# Shared styles: rounded buttons, slim scroll bars (as the Home Launcher's), text boxes, tick boxes,
# round choice buttons, drop-downs, list rows, progress bars and the coloured tabs.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Fill}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Fill}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Small" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="10,4"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="OnBand" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Foreground" Value="#FFFFFF"/><Setter Property="Background" Value="#1AFFFFFF"/><Setter Property="BorderBrush" Value="#66FFFFFF"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="#33FFFFFF"/></Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Tab" TargetType="Button">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="Cursor" Value="Hand"/><Setter Property="FontSize" Value="14.5"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="20,9,20,8"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="Focusable" Value="True"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Grid Background="Transparent">
          <Grid.RowDefinitions><RowDefinition/><RowDefinition Height="4"/></Grid.RowDefinitions>
          <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center"/>
          <Border x:Name="U" Grid.Row="1" Background="{TemplateBinding BorderBrush}" CornerRadius="2" Opacity="0.28"/>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="U" Property="Opacity" Value="0.6"/><Setter Property="Foreground" Value="{Ink}"/></Trigger>
          <Trigger Property="Tag" Value="on"><Setter TargetName="U" Property="Opacity" Value="1"/><Setter Property="Foreground" Value="{Ink}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="7"/><Setter Property="Minimum" Value="0"/><Setter Property="Maximum" Value="100"/><Setter Property="Foreground" Value="{Bar}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid x:Name="TemplateRoot" ClipToBounds="True">
          <Border x:Name="PART_Track" CornerRadius="3.5" Background="{Line}"/>
          <Border x:Name="PART_Indicator" CornerRadius="3.5" Background="{TemplateBinding Foreground}" HorizontalAlignment="Left"/>
          <Border x:Name="Moving" CornerRadius="3.5" Background="{TemplateBinding Foreground}" Width="70" HorizontalAlignment="Left" Visibility="Collapsed">
            <Border.RenderTransform><TranslateTransform x:Name="Slide" X="-70"/></Border.RenderTransform>
          </Border>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsIndeterminate" Value="True">
            <Setter TargetName="PART_Indicator" Property="Visibility" Value="Collapsed"/>
            <Setter TargetName="Moving" Property="Visibility" Value="Visible"/>
            <Trigger.EnterActions><BeginStoryboard x:Name="Run"><Storyboard RepeatBehavior="Forever">
              <DoubleAnimation Storyboard.TargetName="Slide" Storyboard.TargetProperty="X" From="-70" To="200" Duration="0:0:1.4"/>
            </Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><StopStoryboard BeginStoryboardName="Run"/></Trigger.ExitActions>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBox"><Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="Transparent"/><Setter Property="BorderThickness" Value="0"/></Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Padding" Value="0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="0,8,10,8" CornerRadius="6" Margin="0,0,0,2"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="RadioButton">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,8,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Ring" Width="18" Height="18" CornerRadius="9" Background="{Field}" BorderBrush="{Ring}" BorderThickness="1" VerticalAlignment="Center">
            <Ellipse x:Name="Dot" Width="8" Height="8" Fill="{AccentInk}" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Ring" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Ring" Property="Background" Value="{Fill}"/><Setter TargetName="Ring" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Dot" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Ring}" BorderThickness="1" VerticalAlignment="Center">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="8,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Fill}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="34"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="11,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger></Style.Triggers>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="8"/>
    </Style>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Accent}"/><Setter Property="Margin" Value="0,0,0,8"/>
    </Style>
    <Style x:Key="Head" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Soft}"/><Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style x:Key="Note" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12.5"/><Setter Property="Foreground" Value="{Soft}"/><Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style x:Key="FactLabel" TargetType="TextBlock">
      <Setter Property="FontSize" Value="11"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#D6EAFA"/>
    </Style>
    <Style x:Key="FactValue" TargetType="TextBlock">
      <Setter Property="FontSize" Value="14"/><Setter Property="Foreground" Value="#FFFFFF"/><Setter Property="Margin" Value="0,1,0,0"/>
    </Style>
    <Style x:Key="IconText" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/><Setter Property="FontSize" Value="13"/><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="Margin" Value="0,1,8,0"/>
    </Style>
    <Style x:Key="Pill" TargetType="Border">
      <Setter Property="CornerRadius" Value="10"/><Setter Property="Padding" Value="10,2,10,3"/><Setter Property="HorizontalAlignment" Value="Left"/><Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="{Card}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="640" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel>
    <Grid DockPanel.Dock="Top" Height="4">
      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
      <Border Background="{Red}"/><Border Grid.Column="1" Background="{Green}"/><Border Grid.Column="2" Background="{Blue}"/><Border Grid.Column="3" Background="{Yellow}"/>
    </Grid>
    <StackPanel Margin="22,18,22,16">
      <ScrollViewer MaxHeight="460" VerticalScrollBarVisibility="Auto"><TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="21"/></ScrollViewer>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
        <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
        <Button x:Name="MsgNo" MinWidth="84" Margin="0" IsCancel="True"/>
      </StackPanel>
    </StackPanel>
  </DockPanel>
</Window>
'@

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText, [Windows.Window]$Owner = $script:Window)
    if ($env:WU_AUTO_ANSWER) { Write-AppLog "TEST message answered '$($env:WU_AUTO_ANSWER)': $Text"; return ($env:WU_AUTO_ANSWER -eq 'yes') }   # tests only
    $w = New-XamlWindow $script:MessageXaml $Owner
    if (-not $Owner) { $w.WindowStartupLocation = 'CenterScreen' }
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgChoice = 'no'
    $yes.Add_Click({ $script:MsgChoice = 'yes'; [Windows.Window]::GetWindow($this).Close() })
    $no.Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    $script:InDialog = $true
    try { [void]$w.ShowDialog() } finally { $script:InDialog = $false }
    return ($script:MsgChoice -eq 'yes')
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel>
    <Grid DockPanel.Dock="Top" Height="4">
      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
      <Border Background="{Red}"/><Border Grid.Column="1" Background="{Green}"/><Border Grid.Column="2" Background="{Blue}"/><Border Grid.Column="3" Background="{Yellow}"/>
    </Grid>
    <StackPanel Margin="24" MaxWidth="640">
      <StackPanel Orientation="Horizontal">
        <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel VerticalAlignment="Center">
          <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
        </StackPanel>
      </StackPanel>
      <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
      <TextBlock x:Name="AboutWhat" TextWrapping="Wrap" Margin="0,10,0,0"/>
      <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
      <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
      <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
      <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
    </StackPanel>
  </DockPanel>
</Window>
'@

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Windows-Updates.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = "$script:Description."
    $w.FindName('AboutWhat').Text         = 'Checks Windows Update for this PC, installs the updates you tick, hides the ones you don''t want, lists everything Windows Update has installed (and why anything failed, in plain words), uninstalls an update, pauses updates for up to 5 weeks and repairs Windows Update when it''s stuck. It uses the same Windows Update that Settings does; installing, hiding, pausing, uninstalling and repairing ask Windows for admin each time.'
    $w.FindName('AboutData').Text         = "Your settings and the log: $script:DataDir`nNothing is sent anywhere except Windows Update's own checks with Microsoft."
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) $e.Handled = $true; Invoke-Safely { Start-Process $e.Uri.AbsoluteUri } })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  $script:Dot  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    $script:InDialog = $true
    try { [void]$w.ShowDialog() } finally { $script:InDialog = $false }
}
#endregion ABOUT-BOX

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Windows Updates shows what Windows Update has for this PC, installs the ones you tick, and tells you in plain words why anything failed. It's the same Windows Update that Settings uses, with more shown at once: KB numbers, sizes, the kind of each update, its full history, and hiding, pausing and repair in one place.
It's for Windows itself: security and quality updates, .NET, drivers, Defender. Apps from winget are Winget Update Manager's job.
## First time
1. It checks for updates when it opens (you can turn that off in Settings). Or click Check now (F5).
2. Tick what you want installed. Everything is ticked except optional updates and optional drivers.
3. Click Install. Windows asks for admin once; then each update is downloaded and installed, with progress at the bottom.
4. If a restart is needed, a yellow bar says so, with Restart now and Later.
## Admin
- Checking, the history and everything you see need no admin.
- Installing, hiding, unhiding, pausing, resuming, uninstalling and Repair do. Each time, Windows asks (the usual UAC question). Say No and nothing is changed.
- The window itself never runs as admin. A second, hidden copy of Windows Updates does that one job as admin, then closes.
## Try it without touching Windows Update
Start it with -Demo (from the folder: powershell -File Windows-Updates.ps1 -Demo) to see made-up updates and history. Install, Hide, Pause and Repair pretend; nothing real is changed and no admin is asked for.

=== Updates
## The list
- Each row is one update Windows Update offers this PC. The coloured stripe at its left, and the label, say what kind it is: red for security, green for virus and spyware definitions, yellow for drivers and optional updates, blue for everything else.
- Under the title: its KB number (click it to read Microsoft's page about it), its classification, and Downloaded if Windows has already fetched it.
- Importance: Important (security and critical updates), Recommended, or Optional (optional updates, such as previews, and drivers Windows doesn't pick itself).
- Size: the most it will download. Often less: Windows only fetches what's changed.
- Hover over a row to see everything about it, with Microsoft's description.
## Ticking
- Tick the updates to install. Optional updates and optional drivers start unticked.
- Tick all and Untick all are above the list. Space ticks or unticks the selected rows.
## Install
1. Click Install (it says how many are ticked).
2. Windows asks for admin.
3. Each update is downloaded (unless it already is), then installed, one at a time.
4. The progress box in the middle of the window shows which one (Update 2 of 3), its name, whether it's downloading or installing, how far through it is (with MB done of the total while it downloads) and how far through them all. The line at the bottom says the same.
5. Stop after this one (on the box, and at the bottom) stops once the update it's on is finished (an update is never stopped half-way).
6. Afterwards the box says how each one went (Done: 2 installed, restart needed), and why any failed. OK or Esc closes it. It checks again and refreshes the history.
## The progress box
- It shows while Check now, Install, Hide, Unhide, Pause, Resume, Uninstall or Repair is going. Where Windows gives no percentage, the bar moves and it shows how long it's taken.
- Hide (or Esc) puts it away: the job carries on, and the line at the bottom keeps saying how it's going. Closing the window doesn't stop an install either.
- The result stays until you click OK. When all went well, it goes by itself after a few seconds.
## Hide
Hide on a row (or Hide ticked) stops Windows from offering that update. It moves to the Hidden tab. Asks Windows for admin.
## Finding things
Find looks in the titles, KB numbers and kinds. Clear (or Esc) empties it. Ctrl+F goes to the box.

=== Hidden
## Hidden updates
- These are updates you (or another program) hid, so Windows Update doesn't offer or install them.
- Unhide on a row, or tick some and click Unhide ticked, to have them offered again. Asks Windows for admin.
- The list comes from Check now.

=== History
## The list
- Everything Windows Update has installed, or tried to, newest first, with when, the KB number and the result.
- Failed ones are red, with why in plain words and Windows' error code. Succeeded with errors is amber.
- Leave out virus definition updates: Defender's definitions arrive several times a day, so they're left out unless you untick this.
- Show: Everything, Failed only, or Succeeded only. Find looks in the titles, KB numbers, results and reasons.
- Microsoft Store apps that came through Windows Update are listed as Store app.
## Uninstall
1. Uninstall is on installed updates that have a KB number (not definitions or drivers).
2. It asks first. Then Windows asks for admin, and Windows' own update remover (wusa) asks once more and removes it.
3. Most need a restart afterwards.
Some updates can't be removed this way: most cumulative updates since 2021 come with the servicing stack and are permanent. It says so; Settings > Windows Update > Update history > Uninstall updates may still offer them.
## If the history is empty
Repair renames Windows Update's own records, so the history starts again from then. The old records are kept (see Settings & repair).

=== Settings & repair
## Pause updates
- Pick 1 to 5 weeks and click Pause. Windows Update stops installing updates until then. This is the same pause as Settings > Windows Update > Pause updates, and Windows shows it there too.
- Resume turns it back on. Both ask Windows for admin.
- The header says whether updates are paused, and until when.
## Repair Windows Update
For when updates won't download or keep failing. It asks first, then (as admin):
1. Stops Windows Update, BITS (the background download service) and Cryptographic Services.
2. Renames C:\Windows\SoftwareDistribution (Windows Update's downloads and records) and C:\Windows\System32\catroot2 (its signature cache), adding .old- and today's date and time to their names.
3. Starts the services again. Windows makes both folders afresh.
Nothing is deleted. Afterwards, Check now finds and downloads updates again from scratch, and the History list starts again (Settings' own update history too). When all is well, you can delete the .old- folders to free the space.
## The look
Same as Windows, Light or Dark. Saved straight away, used from the next start.
## Check when it opens
Untick it to check only when you click Check now.

=== More
## Every button
- Check now: asks Windows Update what it has for this PC (F5).
- Help: this Help (F1). About: the version, where things are kept, and Close.
- The tabs: Updates (blue), Hidden (yellow), History (green), Settings (red).
- The progress box: Hide, Stop after this one, and OK on the result.
- Updates: Install, Stop after this one, Tick all, Untick all, Hide ticked, Hide on a row, and the KB links.
- Hidden: Unhide ticked, Unhide on a row.
- History: Refresh, Uninstall on a row, Leave out virus definition updates, Show.
- Clear beside each Find box empties it.
- Settings: Pause, Resume, Repair Windows Update, Open Windows Update in Settings, the look and Check when it opens.
- The restart bar: Restart now (asks first) and Later.
## Keyboard
- F1: this Help. F5: Check now. Esc: hide the progress box, or close its result (Enter too).
- Ctrl+1, 2, 3, 4: the tabs.
- Ctrl+F: the Find box on the tab you're on. Esc in a box: clear it.
- Space in the list: tick or untick the selected rows.
## Where things are kept
- Your settings: %APPDATA%\Windows Updates\settings.json.
- The log (what was installed, hidden, paused, uninstalled or repaired, and any errors): Windows Updates.log in the same folder. The admin part writes to it too.
- About shows the full path.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as History. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel>
    <Grid DockPanel.Dock="Top" Height="4">
      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
      <Border Background="{Red}"/><Border Grid.Column="1" Background="{Green}"/><Border Grid.Column="2" Background="{Blue}"/><Border Grid.Column="3" Background="{Yellow}"/>
    </Grid>
    <DockPanel Margin="24,18,24,16">
      <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
      <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
      <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
        <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
      </Border>
    </DockPanel>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    $script:InDialog = $true
    try { [void]$w.ShowDialog() } finally { $script:InDialog = $false }
}

#region SCREEN
# ---------------------------------------------------------------------------
#  Main window: the blue header with the facts, the four-colour stripe, the
#  tabs (Updates, Hidden, History, Settings), the restart bar and the status bar
# ---------------------------------------------------------------------------
$script:UpdateRowXaml = @'
              <DataTemplate>
                <Grid Background="Transparent" ToolTipService.InitialShowDelay="700" ToolTipService.ShowDuration="60000">
                  <Grid.ToolTip><ToolTip MaxWidth="640"><TextBlock Text="{Binding Info}" TextWrapping="Wrap" LineHeight="20"/></ToolTip></Grid.ToolTip>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="14"/><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="130"/><ColumnDefinition Width="130"/><ColumnDefinition Width="96"/><ColumnDefinition Width="ACTW"/></Grid.ColumnDefinitions>
                  <Border Background="{Binding KindColour}" Width="5" CornerRadius="2.5" HorizontalAlignment="Left" Margin="3,-2,0,-2"/>
                  <CheckBox Grid.Column="1" IsChecked="{Binding Ticked, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" VerticalAlignment="Center" ToolTip="Tick to include it"/>
                  <StackPanel Grid.Column="2" Margin="0,0,14,0" VerticalAlignment="Center">
                    <TextBlock Text="{Binding Title}" FontWeight="SemiBold" TextWrapping="Wrap"/>
                    <WrapPanel Margin="0,2,0,0">
                      <TextBlock x:Name="KbLine" FontSize="12.5" Margin="0,0,8,0"><Hyperlink NavigateUri="{Binding KbUrl, Mode=OneWay}" Foreground="{Accent}" ToolTip="Microsoft's page about this update"><Run Text="{Binding KbText, Mode=OneWay}"/></Hyperlink></TextBlock>
                      <TextBlock Text="{Binding Extra}" FontSize="12.5" Foreground="{Soft}" TextWrapping="Wrap"/>
                    </WrapPanel>
                  </StackPanel>
                  <Border Grid.Column="3" Style="{StaticResource Pill}" Background="{Binding KindColour}"><TextBlock Text="{Binding KindText}" Foreground="#111111" FontSize="12.5" FontWeight="SemiBold"/></Border>
                  <TextBlock Grid.Column="4" Text="{Binding Importance}" VerticalAlignment="Center" Foreground="{Soft}"/>
                  <TextBlock Grid.Column="5" Text="{Binding SizeText}" VerticalAlignment="Center" Foreground="{Soft}" FontSize="13"/>
                  <Button Grid.Column="6" Content="ACTION" Tag="ACTTAG" Style="{StaticResource Small}" Margin="0" HorizontalAlignment="Right" VerticalAlignment="Center" ToolTip="ACTTIP"/>
                </Grid>
                <DataTemplate.Triggers>
                  <DataTrigger Binding="{Binding HasKb}" Value="False"><Setter TargetName="KbLine" Property="Visibility" Value="Collapsed"/></DataTrigger>
                </DataTemplate.Triggers>
              </DataTemplate>
'@

$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1440" Height="920" MinWidth="1120" MinHeight="640" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <Grid Background="{Page}">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

    <!-- The blue header band: name, Windows version, and the facts -->
    <Border Background="{Header}" Padding="20,14,20,14">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <StackPanel Margin="0,0,30,0" VerticalAlignment="Center"><TextBlock Text="LAST CHECKED" Style="{StaticResource FactLabel}"/><TextBlock x:Name="FactChecked" Text="-" Style="{StaticResource FactValue}"/></StackPanel>
          <StackPanel Margin="0,0,30,0" VerticalAlignment="Center"><TextBlock Text="LAST INSTALLED" Style="{StaticResource FactLabel}"/><TextBlock x:Name="FactInstalled" Text="-" Style="{StaticResource FactValue}"/></StackPanel>
          <StackPanel Margin="0,0,30,0" VerticalAlignment="Center"><TextBlock Text="RESTART PENDING" Style="{StaticResource FactLabel}"/>
            <StackPanel Orientation="Horizontal"><Ellipse x:Name="FactRestartDot" Width="9" Height="9" Fill="{Yellow}" Margin="0,2,7,0" VerticalAlignment="Center" Visibility="Collapsed"/><TextBlock x:Name="FactRestart" Text="-" Style="{StaticResource FactValue}"/></StackPanel></StackPanel>
          <StackPanel Margin="0,0,30,0" VerticalAlignment="Center"><TextBlock Text="UPDATES PAUSED" Style="{StaticResource FactLabel}"/><TextBlock x:Name="FactPaused" Text="-" Style="{StaticResource FactValue}"/></StackPanel>
          <Button x:Name="BtnHelp" Content="Help" Style="{StaticResource OnBand}" ToolTip="How it works (F1)" VerticalAlignment="Center"/>
          <Button x:Name="BtnAbout" Content="About" Style="{StaticResource OnBand}" Margin="0" VerticalAlignment="Center"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal">
          <Border Background="#FFFFFF" CornerRadius="9" Padding="4" Margin="0,0,14,0" VerticalAlignment="Center">
            <Image x:Name="ImgLogo" Width="40" Height="40" RenderOptions.BitmapScalingMode="HighQuality"/>
          </Border>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Windows Updates" FontSize="22" FontWeight="SemiBold" Foreground="#FFFFFF"/>
            <TextBlock x:Name="TxtWindows" Foreground="#E3F1FC" FontSize="13"/>
          </StackPanel>
        </StackPanel>
      </DockPanel>
    </Border>

    <!-- The four colours of the flag -->
    <Grid Grid.Row="1" Height="5">
      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
      <Border Background="{Red}"/><Border Grid.Column="1" Background="{Green}"/><Border Grid.Column="2" Background="{Blue}"/><Border Grid.Column="3" Background="{Yellow}"/>
    </Grid>

    <!-- Tabs -->
    <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="16,10,16,0">
      <Button x:Name="TabUpdates" Style="{StaticResource Tab}" BorderBrush="{Blue}" ToolTip="Updates Windows has for this PC (Ctrl+1)"/>
      <Button x:Name="TabHidden" Style="{StaticResource Tab}" BorderBrush="{Yellow}" ToolTip="Updates you've hidden (Ctrl+2)"/>
      <Button x:Name="TabHistory" Style="{StaticResource Tab}" BorderBrush="{Green}" ToolTip="Everything Windows Update has installed (Ctrl+3)"/>
      <Button x:Name="TabSettings" Style="{StaticResource Tab}" BorderBrush="{Red}" Content="Settings" ToolTip="Pause, repair and the look (Ctrl+4)"/>
    </StackPanel>

    <!-- A restart is needed -->
    <Border x:Name="PanelRestart" Grid.Row="3" Background="{Banner}" BorderBrush="{Yellow}" BorderThickness="5,0,0,0" CornerRadius="6" Margin="16,10,16,0" Padding="14,9" Visibility="Collapsed">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
          <Button x:Name="BtnRestartNow" Style="{StaticResource Accent}" Content="Restart now" ToolTip="Restarts the PC (asks first)"/>
          <Button x:Name="BtnRestartLater" Content="Later" Margin="0"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="&#xE777;" FontFamily="Segoe MDL2 Assets" FontSize="16" VerticalAlignment="Center" Margin="0,0,12,0"/>
          <TextBlock x:Name="TxtRestart" Text="Windows needs to restart to finish installing updates." FontWeight="SemiBold" VerticalAlignment="Center" TextWrapping="Wrap"/>
        </StackPanel>
      </DockPanel>
    </Border>

    <Grid Grid.Row="4" Margin="16,10,16,10">
      <!-- ===== Updates ===== -->
      <Border x:Name="PageUpdates" Style="{StaticResource Card}">
        <DockPanel Margin="14,12,8,12">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,8,10">
            <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
              <Grid Width="240">
                <TextBox x:Name="TxtFindU" Height="34"/>
                <TextBlock x:Name="HintFindU" Text="Find an update" Foreground="{Soft}" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              </Grid>
              <Button x:Name="BtnClearU" Content="Clear" Style="{StaticResource Small}" Margin="6,0,0,0" IsEnabled="False"/>
            </StackPanel>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnCheck" Style="{StaticResource Accent}" ToolTip="Ask Windows Update what it has for this PC (F5)">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" Style="{StaticResource IconText}"/><TextBlock Text="Check now"/></StackPanel>
              </Button>
              <TextBlock x:Name="TxtUpdatesSum" Foreground="{Soft}" VerticalAlignment="Center" Margin="8,0,0,0" TextWrapping="Wrap"/>
            </StackPanel>
          </DockPanel>
          <DockPanel x:Name="BarUpdates" DockPanel.Dock="Bottom" Margin="0,10,8,0">
            <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
              <Button x:Name="BtnHideTicked" Style="{StaticResource Small}" Content="Hide ticked" ToolTip="Stop Windows offering the ticked updates (asks Windows for admin)"/>
              <Button x:Name="BtnInstall" Style="{StaticResource Accent}" Margin="6,0,0,0" ToolTip="Download and install the ticked updates (asks Windows for admin)">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE896;" Style="{StaticResource IconText}"/><TextBlock x:Name="TxtInstall" Text="Install"/></StackPanel>
              </Button>
            </StackPanel>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnTickAll" Style="{StaticResource Small}" Content="Tick all"/>
              <Button x:Name="BtnUntickAll" Style="{StaticResource Small}" Content="Untick all"/>
              <TextBlock Text="Optional updates and optional drivers start unticked." Style="{StaticResource Note}" VerticalAlignment="Center" Margin="8,0,0,0"/>
            </StackPanel>
          </DockPanel>
          <Border x:Name="HeadUpdates" DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="0,0,22,7">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="14"/><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="130"/><ColumnDefinition Width="130"/><ColumnDefinition Width="96"/><ColumnDefinition Width="80"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="2" Text="Update" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="3" Text="Kind" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="4" Text="Importance" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="5" Text="Size" Style="{StaticResource Head}"/>
            </Grid>
          </Border>
          <Grid>
            <ListBox x:Name="LstUpdates" SelectionMode="Extended" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
              <ListBox.ItemTemplate>
UPDATEROW
              </ListBox.ItemTemplate>
            </ListBox>
            <StackPanel x:Name="EmptyUpdates" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="560" Visibility="Collapsed">
              <TextBlock x:Name="EmptyUpdatesIcon" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="46" Foreground="{Green}" HorizontalAlignment="Center"/>
              <TextBlock x:Name="TxtEmptyUpdates" TextWrapping="Wrap" TextAlignment="Center" Margin="0,14,0,14" FontSize="15"/>
            </StackPanel>
          </Grid>
        </DockPanel>
      </Border>

      <!-- ===== Hidden ===== -->
      <Border x:Name="PageHidden" Style="{StaticResource Card}" Visibility="Collapsed">
        <DockPanel Margin="14,12,8,12">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,8,10">
            <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
              <Grid Width="240">
                <TextBox x:Name="TxtFindH" Height="34"/>
                <TextBlock x:Name="HintFindH" Text="Find a hidden update" Foreground="{Soft}" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              </Grid>
              <Button x:Name="BtnClearH" Content="Clear" Style="{StaticResource Small}" Margin="6,0,0,0" IsEnabled="False"/>
            </StackPanel>
            <TextBlock x:Name="TxtHiddenSum" Foreground="{Soft}" VerticalAlignment="Center" TextWrapping="Wrap" Text="Updates hidden here aren't offered or installed by Windows Update until you unhide them."/>
          </DockPanel>
          <DockPanel DockPanel.Dock="Bottom" Margin="0,10,8,0">
            <Button x:Name="BtnUnhideTicked" DockPanel.Dock="Right" Style="{StaticResource Accent}" Margin="0" Content="Unhide ticked" ToolTip="Have Windows offer the ticked updates again (asks Windows for admin)"/>
            <TextBlock Text="The list comes from Check now." Style="{StaticResource Note}" VerticalAlignment="Center"/>
          </DockPanel>
          <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="0,0,22,7">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="14"/><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="130"/><ColumnDefinition Width="130"/><ColumnDefinition Width="96"/><ColumnDefinition Width="90"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="2" Text="Hidden update" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="3" Text="Kind" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="4" Text="Importance" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="5" Text="Size" Style="{StaticResource Head}"/>
            </Grid>
          </Border>
          <Grid>
            <ListBox x:Name="LstHidden" SelectionMode="Extended" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
              <ListBox.ItemTemplate>
HIDDENROW
              </ListBox.ItemTemplate>
            </ListBox>
            <TextBlock x:Name="TxtEmptyHidden" TextWrapping="Wrap" TextAlignment="Center" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="520" FontSize="15" Visibility="Collapsed"/>
          </Grid>
        </DockPanel>
      </Border>

      <!-- ===== History ===== -->
      <Border x:Name="PageHistory" Style="{StaticResource Card}" Visibility="Collapsed">
        <DockPanel Margin="14,12,8,12">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,8,10">
            <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
              <Grid Width="240">
                <TextBox x:Name="TxtFindR" Height="34"/>
                <TextBlock x:Name="HintFindR" Text="Find in the history" Foreground="{Soft}" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              </Grid>
              <Button x:Name="BtnClearR" Content="Clear" Style="{StaticResource Small}" Margin="6,0,0,0" IsEnabled="False"/>
            </StackPanel>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnHistory" Style="{StaticResource Small}" ToolTip="Read the history again">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" Style="{StaticResource IconText}" FontSize="12"/><TextBlock Text="Refresh"/></StackPanel>
              </Button>
              <TextBlock Text="Show" VerticalAlignment="Center" Margin="8,0,8,0" Foreground="{Soft}"/>
              <ComboBox x:Name="CmbShowR" Width="170">
                <ComboBoxItem Content="Everything" Tag="All" IsSelected="True"/><ComboBoxItem Content="Failed only" Tag="Failed"/><ComboBoxItem Content="Succeeded only" Tag="Good"/>
              </ComboBox>
              <CheckBox x:Name="ChkHideDefs" Content="Leave out virus definition updates" Margin="16,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </DockPanel>
          <TextBlock x:Name="TxtHistorySum" DockPanel.Dock="Bottom" Style="{StaticResource Note}" Margin="2,10,8,0"/>
          <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="0,0,22,7">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="14"/><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="300"/><ColumnDefinition Width="100"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="1" Text="When" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="2" Text="Update" Style="{StaticResource Head}"/>
              <TextBlock Grid.Column="3" Text="Result" Style="{StaticResource Head}"/>
            </Grid>
          </Border>
          <Grid>
            <ListBox x:Name="LstHistory" ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling">
              <ListBox.ItemTemplate>
                <DataTemplate>
                  <Grid Background="Transparent" ToolTipService.InitialShowDelay="700" ToolTipService.ShowDuration="60000">
                    <Grid.ToolTip><ToolTip MaxWidth="640"><TextBlock Text="{Binding Info}" TextWrapping="Wrap" LineHeight="20"/></ToolTip></Grid.ToolTip>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="14"/><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="300"/><ColumnDefinition Width="100"/></Grid.ColumnDefinitions>
                    <Border Background="{Binding KindColour}" Width="5" CornerRadius="2.5" HorizontalAlignment="Left" Margin="3,-2,0,-2"/>
                    <TextBlock Grid.Column="1" Text="{Binding WhenText}" Foreground="{Soft}" VerticalAlignment="Center" FontSize="13"/>
                    <StackPanel Grid.Column="2" Margin="0,0,14,0" VerticalAlignment="Center">
                      <TextBlock Text="{Binding Title}" FontWeight="SemiBold" TextWrapping="Wrap"/>
                      <WrapPanel Margin="0,2,0,0">
                        <TextBlock x:Name="KbLine" FontSize="12.5" Margin="0,0,8,0"><Hyperlink NavigateUri="{Binding KbUrl, Mode=OneWay}" Foreground="{Accent}" ToolTip="Microsoft's page about this update"><Run Text="{Binding KbText, Mode=OneWay}"/></Hyperlink></TextBlock>
                        <TextBlock Text="{Binding Operation}" FontSize="12.5" Foreground="{Soft}"/>
                      </WrapPanel>
                    </StackPanel>
                    <StackPanel Grid.Column="3" VerticalAlignment="Center" Margin="0,0,12,0">
                      <StackPanel Orientation="Horizontal">
                        <Ellipse x:Name="Dot" Width="10" Height="10" Fill="{Good}" Margin="0,0,8,0" VerticalAlignment="Center"/>
                        <TextBlock x:Name="Res" Text="{Binding Result}" VerticalAlignment="Center" FontWeight="SemiBold"/>
                      </StackPanel>
                      <TextBlock x:Name="Why" Text="{Binding Reason}" FontSize="12.5" Foreground="{Bad}" TextWrapping="Wrap" Margin="18,2,0,0"/>
                    </StackPanel>
                    <Button x:Name="BtnUn" Grid.Column="4" Content="Uninstall" Tag="uninstall" Style="{StaticResource Small}" Margin="0" HorizontalAlignment="Right" VerticalAlignment="Center" ToolTip="Remove this update (asks first)"/>
                  </Grid>
                  <DataTemplate.Triggers>
                    <DataTrigger Binding="{Binding HasKb}" Value="False"><Setter TargetName="KbLine" Property="Visibility" Value="Collapsed"/></DataTrigger>
                    <DataTrigger Binding="{Binding HasReason}" Value="False"><Setter TargetName="Why" Property="Visibility" Value="Collapsed"/></DataTrigger>
                    <DataTrigger Binding="{Binding CanUninstall}" Value="False"><Setter TargetName="BtnUn" Property="Visibility" Value="Collapsed"/></DataTrigger>
                    <DataTrigger Binding="{Binding Tone}" Value="Bad"><Setter TargetName="Dot" Property="Fill" Value="{Bad}"/><Setter TargetName="Res" Property="Foreground" Value="{Bad}"/></DataTrigger>
                    <DataTrigger Binding="{Binding Tone}" Value="Warn"><Setter TargetName="Dot" Property="Fill" Value="{Warn}"/><Setter TargetName="Res" Property="Foreground" Value="{Warn}"/><Setter TargetName="Why" Property="Foreground" Value="{Warn}"/></DataTrigger>
                    <DataTrigger Binding="{Binding Tone}" Value="Soft"><Setter TargetName="Dot" Property="Fill" Value="{Ring}"/></DataTrigger>
                  </DataTemplate.Triggers>
                </DataTemplate>
              </ListBox.ItemTemplate>
            </ListBox>
            <TextBlock x:Name="TxtEmptyHistory" TextWrapping="Wrap" TextAlignment="Center" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="540" FontSize="15" Visibility="Collapsed"/>
          </Grid>
        </DockPanel>
      </Border>

      <!-- ===== Settings ===== -->
      <ScrollViewer x:Name="PageSettings" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="0,0,6,0" MaxWidth="1000" HorizontalAlignment="Left">
          <Border Style="{StaticResource Card}" Padding="20,16" Margin="0,0,0,12">
            <StackPanel>
              <TextBlock Text="Pause updates" Style="{StaticResource Section}"/>
              <TextBlock x:Name="TxtPauseState" FontWeight="SemiBold" Margin="0,0,0,10"/>
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="Pause for" VerticalAlignment="Center" Margin="0,0,10,0"/>
                <ComboBox x:Name="CmbWeeks" Width="120" Margin="0,0,12,0">
                  <ComboBoxItem Content="1 week" Tag="1"/><ComboBoxItem Content="2 weeks" Tag="2"/><ComboBoxItem Content="3 weeks" Tag="3"/><ComboBoxItem Content="4 weeks" Tag="4"/><ComboBoxItem Content="5 weeks" Tag="5"/>
                </ComboBox>
                <Button x:Name="BtnPause" Style="{StaticResource Accent}" Content="Pause" ToolTip="Pause Windows Update (asks Windows for admin)"/>
                <Button x:Name="BtnResume" Content="Resume" ToolTip="Turn updates back on (asks Windows for admin)"/>
              </StackPanel>
              <TextBlock Style="{StaticResource Note}" Margin="0,10,0,0" Text="The same pause as Settings &gt; Windows Update &gt; Pause updates, and Windows shows it there too. Windows allows up to 5 weeks at a time; when the pause ends, it installs what's waiting before it can be paused again."/>
            </StackPanel>
          </Border>
          <Border Style="{StaticResource Card}" Padding="20,16" Margin="0,0,0,12">
            <StackPanel>
              <TextBlock Text="Repair Windows Update" Style="{StaticResource Section}"/>
              <TextBlock TextWrapping="Wrap" Text="For when updates won't download, Check now keeps failing, or the same update fails again and again. It stops Windows Update, BITS and Cryptographic Services, renames the SoftwareDistribution and catroot2 folders (kept, with .old- and the date on their names, so nothing is deleted), and starts the services again. Windows then makes both folders afresh."/>
              <TextBlock Style="{StaticResource Note}" Margin="0,8,0,10" Text="Afterwards updates are downloaded again from scratch, and the History list starts again from then. Asks first, then asks Windows for admin."/>
              <StackPanel Orientation="Horizontal">
                <Button x:Name="BtnRepair" Content="Repair Windows Update..." ToolTip="Asks first"/>
                <Button x:Name="BtnOpenWu" Content="Open Windows Update in Settings" ToolTip="Windows' own Windows Update page"/>
              </StackPanel>
            </StackPanel>
          </Border>
          <Border Style="{StaticResource Card}" Padding="20,16" Margin="0,0,0,12">
            <StackPanel>
              <TextBlock Text="Look and checking" Style="{StaticResource Section}"/>
              <StackPanel Orientation="Horizontal">
                <RadioButton x:Name="RbSystem" Content="Same as Windows" GroupName="Look" Margin="0,0,24,0"/>
                <RadioButton x:Name="RbLight" Content="Light" GroupName="Look" Margin="0,0,24,0"/>
                <RadioButton x:Name="RbDark" Content="Dark" GroupName="Look" Margin="0"/>
              </StackPanel>
              <TextBlock Style="{StaticResource Note}" Margin="0,6,0,12" Text="The look is used from the next start."/>
              <CheckBox x:Name="ChkCheckOnStart" Content="Check for updates when Windows Updates opens"/>
              <DockPanel Margin="0,14,0,0">
                <Button x:Name="BtnSave" DockPanel.Dock="Left" Style="{StaticResource Accent}" Content="Save" MinWidth="84"/>
                <TextBlock x:Name="TxtSaved" Foreground="{Good}" VerticalAlignment="Center" Margin="6,0,0,0" TextWrapping="Wrap"/>
              </DockPanel>
            </StackPanel>
          </Border>
        </StackPanel>
      </ScrollViewer>
    </Grid>

    <!-- The progress box: over the tabs and lists while something is going, then the result. The shadow
         is drawn (three see-through rounded layers), not an effect, so nothing is blurred on every frame. -->
    <Grid x:Name="PanelProgress" Grid.Row="2" Grid.RowSpan="3" Background="{Scrim}" Visibility="Collapsed">
      <Grid HorizontalAlignment="Center" VerticalAlignment="Center" Width="600" Margin="24">
        <Border CornerRadius="18" Background="{Shadow1}" Margin="-9,-6,-9,-15"/>
        <Border CornerRadius="15" Background="{Shadow2}" Margin="-5,-3,-5,-9"/>
        <Border CornerRadius="13" Background="{Shadow3}" Margin="-2,-1,-2,-4"/>
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="12" Padding="24,20,24,18">
          <StackPanel>
            <DockPanel>
              <Button x:Name="BtnPgHide" DockPanel.Dock="Right" Style="{StaticResource Small}" Margin="12,0,0,0" VerticalAlignment="Top" Content="Hide" ToolTip="Hide this box: the line at the bottom keeps saying how it's going"/>
              <Border x:Name="PgBadge" Width="40" Height="40" CornerRadius="20" Background="{Blue}" Margin="0,0,14,0" VerticalAlignment="Center">
                <TextBlock x:Name="PgGlyph" Text="&#xE895;" FontFamily="Segoe MDL2 Assets" FontSize="18" Foreground="#FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <StackPanel VerticalAlignment="Center">
                <TextBlock x:Name="PgTitle" FontSize="19" FontWeight="SemiBold" TextWrapping="Wrap"/>
                <TextBlock x:Name="PgStep" Foreground="{Soft}" FontSize="13.5" Margin="0,2,0,0" TextWrapping="Wrap"/>
              </StackPanel>
            </DockPanel>
            <Grid Height="4" Margin="0,16,0,14">
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
              <Border Background="{Red}" CornerRadius="2" Margin="0,0,3,0"/><Border Grid.Column="1" Background="{Green}" CornerRadius="2" Margin="0,0,3,0"/>
              <Border Grid.Column="2" Background="{Blue}" CornerRadius="2" Margin="0,0,3,0"/><Border Grid.Column="3" Background="{Yellow}" CornerRadius="2"/>
            </Grid>
            <StackPanel x:Name="PgBusy">
              <TextBlock x:Name="PgName" FontWeight="SemiBold" TextWrapping="Wrap" MaxHeight="42" TextTrimming="CharacterEllipsis" LineHeight="20"/>
              <DockPanel Margin="0,8,0,6">
                <TextBlock x:Name="PgItemPct" DockPanel.Dock="Right" FontWeight="SemiBold" Foreground="{Accent}" Margin="12,0,0,0"/>
                <TextBlock x:Name="PgPhase" Foreground="{Soft}" FontSize="13" TextTrimming="CharacterEllipsis"/>
              </DockPanel>
              <ProgressBar x:Name="PgBarItem" Height="10" Foreground="{Blue}"/>
              <StackPanel x:Name="PgAllPanel" Margin="0,16,0,0">
                <DockPanel Margin="0,0,0,6">
                  <TextBlock x:Name="PgAllPct" DockPanel.Dock="Right" FontWeight="SemiBold" Foreground="{Good}" Margin="12,0,0,0"/>
                  <TextBlock x:Name="PgAllText" Foreground="{Soft}" FontSize="13"/>
                </DockPanel>
                <ProgressBar x:Name="PgBarAll" Height="7" Foreground="{Green}"/>
              </StackPanel>
              <TextBlock x:Name="PgNote" Style="{StaticResource Note}" Margin="0,14,0,0" TextWrapping="Wrap"/>
            </StackPanel>
            <StackPanel x:Name="PgDone" Visibility="Collapsed">
              <ScrollViewer MaxHeight="260" VerticalScrollBarVisibility="Auto">
                <TextBlock x:Name="PgResult" TextWrapping="Wrap" LineHeight="21"/>
              </ScrollViewer>
            </StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
              <Button x:Name="BtnPgStop" Content="Stop after this one" Margin="0" Visibility="Collapsed" ToolTip="Stop once the update it's on has finished (an update is never stopped half-way)"/>
              <Button x:Name="BtnPgOk" Style="{StaticResource Accent}" Content="OK" MinWidth="84" Margin="0" Visibility="Collapsed"/>
            </StackPanel>
          </StackPanel>
        </Border>
      </Grid>
    </Grid>

    <!-- Status bar -->
    <Border Grid.Row="5" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="18,8">
      <DockPanel>
        <StackPanel x:Name="PanelBusy" DockPanel.Dock="Right" Orientation="Horizontal" Visibility="Collapsed" Margin="16,0,0,0">
          <Button x:Name="BtnStop" Style="{StaticResource Small}" Content="Stop after this one" Margin="0,0,12,0" Visibility="Collapsed" ToolTip="Stop once the update it's on has finished"/>
          <ProgressBar x:Name="BarBusy" Width="200" VerticalAlignment="Center"/>
        </StackPanel>
        <TextBlock x:Name="TxtAdmin" DockPanel.Dock="Right" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" Margin="16,0,0,0"/>
        <TextBlock x:Name="TxtStatus" Foreground="{Soft}" FontSize="13" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
      </DockPanel>
    </Border>
  </Grid>
</Window>
'@
$updRow = $script:UpdateRowXaml.Replace('ACTW', '80').Replace('ACTION', 'Hide').Replace('ACTTAG', 'hide').Replace('ACTTIP', 'Stop Windows offering this update (asks Windows for admin)')
$hidRow = $script:UpdateRowXaml.Replace('ACTW', '90').Replace('ACTION', 'Unhide').Replace('ACTTAG', 'unhide').Replace('ACTTIP', 'Have Windows offer this update again (asks Windows for admin)')
$mainXaml = $mainXaml.Replace('UPDATEROW', $updRow).Replace('HIDDENROW', $hidRow)

function Set-Status([string]$Text, [string]$Tone = 'Soft') {
    $script:UI.TxtStatus.Text = $Text
    $script:UI.TxtStatus.Foreground = Get-Brush $Tone
    $script:UI.TxtStatus.ToolTip = $Text
}

function Invoke-Safely([scriptblock]$Action) {
    <# Every click and key goes through this: if something goes wrong the app says so and writes the log, instead of closing. #>
    try { & $Action }
    catch {
        Write-AppLog "Error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        if ($script:UI) { Set-Status "Something went wrong: $($_.Exception.Message)" 'Bad' }
        else { [void](Show-AppMessage "Something went wrong:`n`n$($_.Exception.Message)") }
    }
}

$script:Updates = New-Object 'System.Collections.Generic.List[WinUpd.Row]'
$script:Hidden  = New-Object 'System.Collections.Generic.List[WinUpd.Row]'
$script:History = New-Object 'System.Collections.Generic.List[WinUpd.HistoryRow]'
$script:ShownU  = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinUpd.Row]'
$script:ShownH  = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinUpd.Row]'
$script:ShownR  = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinUpd.HistoryRow]'
$script:Jobs    = @{}       # background reads: name -> @{ PS; Handle; Started }
$script:Checked = $false    # Check now has finished at least once
$script:CheckError = ''
$script:RestartLater = $false

# ---------------------------------------------------------------------------
#  Windows itself: the edition and version, restart pending, paused
# ---------------------------------------------------------------------------
function Get-WindowsText {
    <# Such as "Windows 11 Pro  ·  25H2  ·  build 26100.4652". Windows 11 still calls itself Windows 10 in the registry. #>
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $name = [string]$cv.ProductName
        $build = [int]$cv.CurrentBuild
        if ($build -ge 22000) { $name = $name -replace '^Windows 10', 'Windows 11' }
        $ver = if ($cv.DisplayVersion) { [string]$cv.DisplayVersion } else { [string]$cv.ReleaseId }
        $ubr = if ($null -ne $cv.UBR) { ".$($cv.UBR)" } else { '' }
        return (@($name, $ver, "build $build$ubr") | Where-Object { $_ }) -join "  $script:Dot  "
    } catch { return 'Windows' }
}

function Test-RestartPending {
    if ($script:DemoMode) { return [bool]$script:DemoReboot }
    try { if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) { return $true } } catch { Write-Verbose 'no SystemInfo' }
    foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        if (Test-Path -LiteralPath $k) { return $true }
    }
    return $false
}

function Get-PauseEnd {
    <# When the pause ends (local time), or $null if updates aren't paused. #>
    $raw = if ($script:DemoMode) { [string]$script:Settings.DemoPause }
           else { try { [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' -Name PauseUpdatesExpiryTime -ErrorAction Stop).PauseUpdatesExpiryTime } catch { '' } }
    if (-not $raw) { return $null }
    $d = [DateTime]::MinValue
    if (-not [DateTime]::TryParse($raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal', [ref]$d)) { return $null }
    $local = [DateTime]::SpecifyKind($d, 'Utc').ToLocalTime()
    if ($local -le (Get-Date)) { return $null }
    return $local
}

function Get-AutoUpdateDates {
    <# Windows Update's own last-checked and last-installed times (UTC in, local out). #>
    $r = @{ Search = [DateTime]::MinValue; Install = [DateTime]::MinValue }
    if ($script:DemoMode) { $r.Search = (Get-Date).AddHours(-5); $r.Install = (Get-Date).AddDays(-1).AddHours(-3); return $r }
    try {
        $res = (New-Object -ComObject Microsoft.Update.AutoUpdate).Results
        foreach ($p in @(@('Search', 'LastSearchSuccessDate'), @('Install', 'LastInstallationSuccessDate'))) {
            $v = $res.($p[1])
            if ($v -is [DateTime] -and $v.Year -gt 2000) { $r[$p[0]] = [DateTime]::SpecifyKind($v, 'Utc').ToLocalTime() }
        }
    } catch { Write-Verbose 'no AutoUpdate results' }
    return $r
}

function Update-Header {
    $ui = $script:UI
    $now = Get-Date
    $au = Get-AutoUpdateDates
    $mine = [DateTime]::MinValue
    if ($script:Settings.LastCheck) { try { $mine = [DateTime]::Parse($script:Settings.LastCheck, [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind').ToLocalTime() } catch { $mine = [DateTime]::MinValue } }
    $checked = if ($mine -gt $au.Search) { $mine } else { $au.Search }
    $ui.FactChecked.Text = [WinUpd.Text]::When($checked, $now)
    # Last installed: the newest update that installed, leaving out the virus definitions (they come
    # several times a day). Before the history is read, Windows' own date.
    $inst = @($script:History | Where-Object { $_.Operation -eq 'Installed' -and $_.Tone -ne 'Bad' -and $_.Tone -ne 'Soft' -and -not $_.IsDefinition } | Select-Object -First 1)
    $instDate = if ($inst.Count) { $inst[0].When } else { $au.Install }
    $ui.FactInstalled.Text = [WinUpd.Text]::When($instDate, $now)
    $ui.FactInstalled.ToolTip = if ($inst.Count) { "$($inst[0].Title)`n(virus definition updates aren't counted)" } else { $null }
    $script:RestartPending = Test-RestartPending
    $ui.FactRestart.Text = if ($script:RestartPending) { 'Yes' } else { 'No' }
    $ui.FactRestartDot.Visibility = if ($script:RestartPending) { 'Visible' } else { 'Collapsed' }
    $ui.PanelRestart.Visibility = if ($script:RestartPending -and -not $script:RestartLater) { 'Visible' } else { 'Collapsed' }
    $pause = Get-PauseEnd
    $ui.FactPaused.Text = if ($pause) { "Until $($pause.ToString('ddd d MMM'))" } else { 'No' }
    $ui.TxtPauseState.Text = if ($pause) { "Updates are paused until $($pause.ToString('dddd d MMMM yyyy, HH:mm'))." } else { 'Updates aren''t paused.' }
    $ui.TxtPauseState.Foreground = Get-Brush $(if ($pause) { 'Warn' } else { 'Good' })
    $ui.BtnResume.IsEnabled = [bool]$pause -and -not $script:WorkerJob
}

# ---------------------------------------------------------------------------
#  Reading Windows Update in the background (no admin): Check now and History.
#  Each runs in a runspace of its own, so the window never freezes.
# ---------------------------------------------------------------------------
$script:CheckScript = {
    param([bool]$Demo)
    $out = @{ Ok = $true; Error = ''; Code = 0; Demo = $Demo; Updates = @(); Hidden = @() }
    if ($Demo) { Start-Sleep -Milliseconds 1800; return $out }
    $convert = {
        param($u)
        $cls = ''
        foreach ($c in $u.Categories) { if ([string]$c.Type -eq 'UpdateClassification') { $cls = [string]$c.Name; break } }
        $kbs = @($u.KBArticleIDs | ForEach-Object { [string]$_ })
        $reboot = 0; try { $reboot = [int]$u.InstallationBehavior.RebootBehavior } catch { $reboot = 0 }
        @{
            Id = [string]$u.Identity.UpdateID; Title = [string]$u.Title; Kb = $(if ($kbs.Count) { $kbs[0] } else { '' })
            Type = [int]$u.Type; BrowseOnly = [bool]$u.BrowseOnly; AutoSelect = [bool]$u.AutoSelectOnWebSites
            Severity = [string]$u.MsrcSeverity; MaxSize = [double]$u.MaxDownloadSize; MinSize = [double]$u.MinDownloadSize
            Downloaded = [bool]$u.IsDownloaded; Classification = $cls; Description = [string]$u.Description
            Reboot = $reboot; Mandatory = [bool]$u.IsMandatory
        }
    }
    try {
        $s = New-Object -ComObject Microsoft.Update.Session
        $s.ClientApplicationID = 'Windows Updates'
        $q = $s.CreateUpdateSearcher()
        $r = $q.Search('IsInstalled=0 and IsHidden=0')
        $out.Updates = @(foreach ($u in $r.Updates) { & $convert $u })
        $h = $q.Search('IsInstalled=0 and IsHidden=1')
        $out.Hidden = @(foreach ($u in $h.Updates) { & $convert $u })
    } catch {
        $out.Ok = $false; $out.Error = $_.Exception.Message; $out.Code = [int]$_.Exception.HResult
        if ($_.Exception.InnerException) { $out.Code = [int]$_.Exception.InnerException.HResult }
    }
    return $out
}

$script:HistoryScript = {
    param([bool]$Demo)
    $out = @{ Ok = $true; Error = ''; Code = 0; Demo = $Demo; Items = @() }
    if ($Demo) { Start-Sleep -Milliseconds 700; return $out }
    try {
        $q = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $n = [int]$q.GetTotalHistoryCount()
        if ($n -gt 0) {
            $out.Items = @(foreach ($e in $q.QueryHistory(0, [Math]::Min($n, 3000))) {
                    if (-not $e.Title) { continue }
                    @{ Date = [DateTime]$e.Date; Title = [string]$e.Title; Operation = [int]$e.Operation; Result = [int]$e.ResultCode
                       HResult = [int]$e.HResult; Id = [string]$e.UpdateIdentity.UpdateID; Description = [string]$e.Description; Client = [string]$e.ClientApplicationID }
                })
        }
    } catch { $out.Ok = $false; $out.Error = $_.Exception.Message; $out.Code = [int]$_.Exception.HResult }
    return $out
}

function Start-BgJob {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Script)
    if ($script:Jobs.ContainsKey($Name)) { return $false }
    $ps = [powershell]::Create()
    $ps.Runspace = [runspacefactory]::CreateRunspace()
    $ps.Runspace.Open()
    [void]$ps.AddScript($Script.ToString()).AddArgument($script:DemoMode)
    $script:Jobs[$Name] = @{ PS = $ps; Handle = $ps.BeginInvoke(); Started = Get-Date }
    Show-Busy
    return $true
}

function Watch-BgJobs {
    if ($script:Jobs.ContainsKey('check') -and $script:Box -and $script:Box.Kind -eq 'check' -and $script:Box.Mode -eq 'busy') {
        $script:UI.PgPhase.Text = "Waiting for Windows Update  $script:Dot  $(Get-Elapsed $script:Box.Started)"
    }
    foreach ($name in @($script:Jobs.Keys)) {
        $j = $script:Jobs[$name]
        if (-not $j.Handle.IsCompleted) { continue }
        $script:Jobs.Remove($name)
        $out = $null
        try { $out = @($j.PS.EndInvoke($j.Handle))[0] }
        catch { $out = @{ Ok = $false; Error = $_.Exception.Message; Code = 0 } }
        foreach ($e in @($j.PS.Streams.Error)) { Write-AppLog "Background ${name}: $e" }
        try { $j.PS.Runspace.Dispose(); $j.PS.Dispose() } catch { Write-Verbose 'already gone' }
        if (-not $out) { $out = @{ Ok = $false; Error = 'No answer from Windows Update.'; Code = 0 } }
        switch ($name) {
            'check' { Complete-Check $out ((Get-Date) - $j.Started) }
            'history' { Complete-History $out }
        }
        Show-Busy
    }
}

function Show-Busy {
    <# The bar at the bottom: moving while reading, the worker's own progress while it works. #>
    $ui = $script:UI
    if (-not $ui) { return }
    if ($script:WorkerJob) { $ui.PanelBusy.Visibility = 'Visible'; $ui.BarBusy.IsIndeterminate = $false; return }
    if ($script:Jobs.Count) { $ui.PanelBusy.Visibility = 'Visible'; $ui.BarBusy.IsIndeterminate = $true; $ui.BtnStop.Visibility = 'Collapsed' }
    else { $ui.PanelBusy.Visibility = 'Collapsed'; $ui.BarBusy.IsIndeterminate = $false }
    $ui.BtnCheck.IsEnabled = -not $script:Jobs.ContainsKey('check') -and -not $script:WorkerJob
    $ui.BtnHistory.IsEnabled = -not $script:Jobs.ContainsKey('history')
}

# ---------------------------------------------------------------------------
#  The progress box: in the middle of the window while something is going
#  (the line at the bottom says it too), then the result until OK.
# ---------------------------------------------------------------------------
$script:BoxKinds = @{
    check     = @{ Glyph = 0xE895; Colour = 'Blue' }     # the two arrows
    install   = @{ Glyph = 0xE896; Colour = 'Blue' }     # download
    hide      = @{ Glyph = 0xED1A; Colour = 'Yellow' }   # crossed-out eye
    unhide    = @{ Glyph = 0xE7B3; Colour = 'Yellow' }   # eye
    pause     = @{ Glyph = 0xE769; Colour = 'Yellow' }
    resume    = @{ Glyph = 0xE768; Colour = 'Green' }
    uninstall = @{ Glyph = 0xE74D; Colour = 'Red' }      # bin
    repair    = @{ Glyph = 0xE90F; Colour = 'Red' }      # spanner
    Good      = @{ Glyph = 0xE73E; Colour = 'Green' }    # tick
    Warn      = @{ Glyph = 0xE7BA; Colour = 'Yellow' }   # warning
    Bad       = @{ Glyph = 0xE711; Colour = 'Red' }      # cross
}
$script:BoxNotes = @{
    check     = 'This can take a minute or two. You can hide this box and carry on.'
    install   = "Each update is downloaded (unless it already is), then installed, one at a time. You can hide this box and carry on; closing the window doesn't stop it."
    hide      = "Windows won't offer hidden updates until you unhide them."
    unhide    = 'Windows offers them again from the next check.'
    pause     = 'The same pause as Settings > Windows Update > Pause updates.'
    resume    = 'Windows Update carries on as before.'
    uninstall = "Windows' own update remover may ask once more before it removes it."
    repair    = 'Nothing is deleted: the two folders are renamed, with the date on their names.'
}
$script:Box = $null

function Set-BoxBadge([string]$Kind) {
    $k = $script:BoxKinds[$Kind]
    $ui = $script:UI
    $ui.PgBadge.Background = Get-Brush $k.Colour
    $ui.PgGlyph.Text = [string][char]$k.Glyph
    # White on blue, green and red; dark on the flag's yellow, which white doesn't show up on.
    $ui.PgGlyph.Foreground = $script:BrushConv.ConvertFromString($(if ($k.Colour -eq 'Yellow') { '#1B1F24' } else { '#FFFFFF' }))
}

function Get-Elapsed([datetime]$Since) {
    $t = (Get-Date) - $Since
    return '{0}:{1:00}' -f [int][Math]::Floor($t.TotalMinutes), $t.Seconds
}

function Open-ProgressBox {
    <# Shows the box for a new job (check, install, hide, unhide, pause, resume, uninstall or repair). #>
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Title, [string]$Step = '', [string]$Name = '', [switch]$Stoppable)
    $ui = $script:UI
    if (-not $ui) { return }
    if ($script:BoxTimer) { $script:BoxTimer.Stop() }
    $script:Box = @{ Kind = $Kind; Mode = 'busy'; Started = Get-Date }
    Set-BoxBadge $Kind
    $ui.PgTitle.Text = $Title
    $ui.PgStep.Text = $Step; $ui.PgStep.Visibility = if ($Step) { 'Visible' } else { 'Collapsed' }
    $ui.PgName.Text = $Name; $ui.PgName.Visibility = if ($Name) { 'Visible' } else { 'Collapsed' }
    $ui.PgPhase.Text = ''; $ui.PgItemPct.Text = ''
    $ui.PgBarItem.Value = 0; $ui.PgBarItem.IsIndeterminate = $true
    $ui.PgAllPanel.Visibility = 'Collapsed'; $ui.PgBarAll.Value = 0
    $ui.PgNote.Text = [string]$script:BoxNotes[$Kind]
    $ui.PgBusy.Visibility = 'Visible'; $ui.PgDone.Visibility = 'Collapsed'
    $ui.BtnPgStop.Visibility = if ($Stoppable) { 'Visible' } else { 'Collapsed' }
    $ui.BtnPgStop.IsEnabled = $true; $ui.BtnPgStop.Content = 'Stop after this one'
    $ui.BtnPgOk.Visibility = 'Collapsed'; $ui.BtnPgHide.Visibility = 'Visible'
    $ui.PanelProgress.Visibility = 'Visible'
}

function Update-ProgressBox {
    <# From the admin part's status file while it works (or, with no status, just the clock). #>
    param($St, [string]$Action)
    $b = $script:Box
    if (-not $b -or $b.Mode -ne 'busy') { return }
    $ui = $script:UI
    $clock = Get-Elapsed $b.Started
    if (-not $St) { $ui.PgPhase.Text = "Working $script:Dot $clock"; return }
    $cur = [int]$St.Current; $total = [int]$St.Total; $all = [int]$St.Percent
    if ($Action -in 'install', 'hide', 'unhide' -and $cur -gt 0 -and $total -gt 0) {
        $ui.PgStep.Text = "Update $cur of $total"; $ui.PgStep.Visibility = 'Visible'
        $ui.PgName.Text = [string]$St.Title; $ui.PgName.Visibility = 'Visible'
        if ($Action -eq 'install') {
            $item = [int]$St.ItemPercent
            $phase = if ($St.Phase) { [string]$St.Phase } else { 'Starting' }
            if ($St.Phase -eq 'Downloading' -and [double]$St.BytesTotal -gt 0) { $phase += "  $script:Dot  $([WinUpd.Text]::Size([double]$St.BytesDone)) of $([WinUpd.Text]::Size([double]$St.BytesTotal))" }
            if ($item -ge 0) { $ui.PgBarItem.IsIndeterminate = $false; $ui.PgBarItem.Value = $item; $ui.PgItemPct.Text = "$item%" }
            else { $ui.PgBarItem.IsIndeterminate = $true; $ui.PgItemPct.Text = ''; $phase += "  $script:Dot  $clock" }
            $ui.PgPhase.Text = $phase
            if ($total -gt 1) {
                $ui.PgAllPanel.Visibility = 'Visible'
                $ui.PgBarAll.Value = $all; $ui.PgAllPct.Text = "$all%"
                $ui.PgAllText.Text = "All $total updates  $script:Dot  $clock"
            } else { $ui.PgAllPanel.Visibility = 'Collapsed' }
        } else {
            $ui.PgPhase.Text = "$(if ($Action -eq 'hide') { 'Hiding' } else { 'Unhiding' })  $script:Dot  $clock"
            $ui.PgBarItem.IsIndeterminate = $false; $ui.PgBarItem.Value = $all; $ui.PgItemPct.Text = "$all%"
        }
        return
    }
    # Pause, resume, uninstall, repair, and finding the updates before an install.
    $ui.PgName.Text = [string]$St.Step; $ui.PgName.Visibility = if ($St.Step) { 'Visible' } else { 'Collapsed' }
    if ($Action -eq 'repair' -and $cur -gt 0) { $ui.PgStep.Text = "Step $cur of 3"; $ui.PgStep.Visibility = 'Visible' }
    if ($St.Indeterminate) { $ui.PgBarItem.IsIndeterminate = $true; $ui.PgItemPct.Text = '' }
    else { $ui.PgBarItem.IsIndeterminate = $false; $ui.PgBarItem.Value = $all; $ui.PgItemPct.Text = "$all%" }
    $ui.PgPhase.Text = "Working  $script:Dot  $clock"
}

function Close-ProgressBox {
    <# The result, in the box, until OK (a good result goes by itself after -Seconds). #>
    param([Parameter(Mandatory)][string]$Title, [string]$Text = '', [ValidateSet('Good', 'Warn', 'Bad')][string]$Tone = 'Good', [int]$Seconds = 8)
    $ui = $script:UI
    if (-not $ui) { return }
    $took = if ($script:Box -and $script:Box.Started) { Get-Elapsed $script:Box.Started } else { '' }
    $script:Box = @{ Kind = $Tone; Mode = 'done'; Started = Get-Date }
    Set-BoxBadge $Tone
    $ui.PgTitle.Text = $Title
    $ui.PgStep.Text = if ($took) { "Finished at $((Get-Date).ToString('HH:mm')), after $took" } else { '' }
    $ui.PgStep.Visibility = if ($took) { 'Visible' } else { 'Collapsed' }
    $ui.PgResult.Text = $Text
    $ui.PgBusy.Visibility = 'Collapsed'; $ui.PgDone.Visibility = if ($Text) { 'Visible' } else { 'Collapsed' }
    $ui.PgBarItem.IsIndeterminate = $false
    $ui.BtnPgStop.Visibility = 'Collapsed'; $ui.BtnPgHide.Visibility = 'Collapsed'; $ui.BtnPgOk.Visibility = 'Visible'
    $ui.PanelProgress.Visibility = 'Visible'
    if ($script:BoxTimer) {
        $script:BoxTimer.Stop()
        if ($Tone -eq 'Good' -and $Seconds -gt 0) { $script:BoxTimer.Interval = [TimeSpan]::FromSeconds($Seconds); $script:BoxTimer.Start() }
    }
    [void]$ui.BtnPgOk.Focus()
}

function Hide-ProgressBox {
    <# OK, Esc or Hide. While something is going it carries on, and the line at the bottom says how. #>
    if ($script:BoxTimer) { $script:BoxTimer.Stop() }
    $script:UI.PanelProgress.Visibility = 'Collapsed'
    if ($script:Box -and $script:Box.Mode -eq 'done') { $script:Box = $null }
}

function Request-WorkerStop {
    <# Stop after this one: the admin part finishes the update it's on, then stops. #>
    $w = $script:WorkerJob
    if (-not $w) { return }
    try {
        [IO.File]::WriteAllText($w.Cancel, 'stop')
        $script:UI.BtnStop.IsEnabled = $false
        $script:UI.BtnPgStop.IsEnabled = $false; $script:UI.BtnPgStop.Content = 'Stopping after this one...'
        Set-Status 'Stopping after the update it''s on...' 'Warn'
    } catch { Write-AppLog "Couldn't ask it to stop: $($_.Exception.Message)" }
}

function Start-Check {
    <# -Quiet (the check after an install, hide or repair): no box, so the result stays in view. #>
    param([switch]$Quiet)
    if ($script:Jobs.ContainsKey('check') -or $script:WorkerJob) { return }
    if (Start-BgJob -Name 'check' -Script $script:CheckScript) {
        Set-Status 'Asking Windows Update what it has for this PC... (this can take a minute or two)'
        $ui = $script:UI
        $ui.TxtUpdatesSum.Text = 'Checking...'
        if (-not $Quiet) { Open-ProgressBox -Kind 'check' -Title 'Checking for updates' -Name 'Asking Windows Update what it has for this PC' }
        if (-not $script:Checked) { Update-Lists }
    }
}

function Start-History {
    if (Start-BgJob -Name 'history' -Script $script:HistoryScript) { if (-not $script:Jobs.ContainsKey('check')) { Set-Status 'Reading the update history...' } }
}

function Get-UpdateKind {
    <# Security, Definitions, Driver, Optional or Update, from what Windows Update says about it. #>
    param([string]$Title, [string]$Classification, [int]$Type, [bool]$BrowseOnly, [string]$Severity)
    if ($Classification -match 'Definition' -or $Title -match 'Security Intelligence Update|definition update') { return 'Definitions' }
    if ($Type -eq 2 -or $Classification -eq 'Drivers') { return 'Driver' }
    if ($Classification -match 'Security|Critical' -or $Severity) { return 'Security' }
    if ($BrowseOnly -or $Title -match '\bPreview\b') { return 'Optional' }
    return 'Update'
}

function Get-HistoryKind([string]$Title) {
    if ($Title -match 'Security Intelligence Update|definition update|Definition Update') { return 'Definitions' }
    if ($Title -match '^[^-]{2,60} - [^-]{2,40} - [\d.]+' -or $Title -match '\bdriver\b') { return 'Driver' }
    if ($Title -match 'Security Update|Cumulative Update(?!.*Preview)|Security platform') { return 'Security' }
    if ($Title -match '\bPreview\b') { return 'Optional' }
    return 'Update'
}

function New-UpdateRow {
    param([Parameter(Mandatory)]$Data)
    $row = New-Object WinUpd.Row
    $row.Id = [string]$Data.Id; $row.Title = [string]$Data.Title
    $kb = [string]$Data.Kb
    if (-not $kb -and $row.Title -match '\bKB(\d{5,8})\b') { $kb = $Matches[1] }
    $row.Kb = $kb
    $row.Category = [string]$Data.Classification
    $row.Kind = Get-UpdateKind -Title $row.Title -Classification $row.Category -Type ([int]$Data.Type) -BrowseOnly ([bool]$Data.BrowseOnly) -Severity ([string]$Data.Severity)
    $row.KindText = $script:KindNames[$row.Kind]
    $row.KindColour = $script:KindColours[$row.Kind]
    $row.Optional = [bool]$Data.BrowseOnly -or ($row.Kind -eq 'Driver' -and -not [bool]$Data.AutoSelect)
    $row.Importance = if ($row.Optional) { 'Optional' } elseif ($row.Kind -eq 'Security' -or $row.Category -match 'Critical') { 'Important' } else { 'Recommended' }
    $row.Bytes = [double]$Data.MaxSize
    $row.SizeText = [WinUpd.Text]::Size($row.Bytes)
    $row.Downloaded = [bool]$Data.Downloaded
    $row.Description = [string]$Data.Description
    $bits = @()
    if ($row.Category) { $bits += $row.Category }
    if ($row.Downloaded) { $bits += 'Downloaded' }
    if ([int]$Data.Reboot -eq 1) { $bits += 'Needs a restart' }
    $row.Extra = $bits -join "  $script:Dot  "
    $info = @($row.Title, "Kind: $($row.KindText)$(if ($row.Category) { " ($($row.Category))" })", "Importance: $($row.Importance)")
    if ($row.Kb) { $info += "KB$($row.Kb): $($row.KbUrl)" }
    if ($row.SizeText) { $info += "Size: up to $($row.SizeText)$(if ([double]$Data.MinSize -gt 0 -and [double]$Data.MinSize -lt $row.Bytes) { " (at least $([WinUpd.Text]::Size([double]$Data.MinSize)))" })" }
    $info += "Downloaded already: $(if ($row.Downloaded) { 'yes' } else { 'no' })"
    $info += "Restart: $(switch ([int]$Data.Reboot) { 1 { 'always needed' } 2 { 'may be needed' } default { 'not needed' } })"
    if ($row.Description) { $info += ''; $info += $row.Description }
    $row.Info = $info -join "`n"
    $row.Ticked = -not $row.Optional
    return $row
}

function Get-DemoData {
    <# Made-up updates, hidden updates and history for -Demo. #>
    $m = (Get-Date).ToString('yyyy-MM')
    $upd = @(
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000001'; Title = "$m Cumulative Update for Windows 11 Version 25H2 for x64-based Systems (KB5071234)"; Kb = '5071234'; Type = 1; BrowseOnly = $false; AutoSelect = $true; Severity = 'Critical'; MaxSize = 812000000; MinSize = 96000000; Downloaded = $true; Classification = 'Security Updates'; Description = 'Install this update to resolve issues in Windows.'; Reboot = 1 }
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000002'; Title = "$m Cumulative Update for .NET Framework 3.5 and 4.8.1 for Windows 11, version 25H2 for x64 (KB5071111)"; Kb = '5071111'; Type = 1; BrowseOnly = $false; AutoSelect = $true; Severity = 'Important'; MaxSize = 71000000; MinSize = 0; Downloaded = $false; Classification = 'Security Updates'; Description = 'A security issue has been identified in a Microsoft software product.'; Reboot = 2 }
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000003'; Title = 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.469.30.0) - Current Channel (Broad)'; Kb = '2267602'; Type = 1; BrowseOnly = $false; AutoSelect = $true; Severity = ''; MaxSize = 18000000; MinSize = 0; Downloaded = $false; Classification = 'Definition Updates'; Description = 'Install this update to revise the files that are used to detect viruses, spyware, and other potentially unwanted software.'; Reboot = 0 }
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000004'; Title = 'Windows Malicious Software Removal Tool x64 - v5.149 (KB890830)'; Kb = '890830'; Type = 1; BrowseOnly = $false; AutoSelect = $true; Severity = ''; MaxSize = 90400000; MinSize = 0; Downloaded = $false; Classification = 'Update Rollups'; Description = 'After the download, this tool runs one time to check your computer for infection by specific, prevalent malicious software.'; Reboot = 0 }
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000005'; Title = "$m Non-security Preview Update for Windows 11 Version 25H2 (KB5072001)"; Kb = '5072001'; Type = 1; BrowseOnly = $true; AutoSelect = $false; Severity = ''; MaxSize = 790000000; MinSize = 0; Downloaded = $false; Classification = 'Updates'; Description = 'Install this update to try out fixes and improvements before the next monthly update.'; Reboot = 1 }
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000006'; Title = 'Realtek Semiconductor Corp. - Audio - 6.0.9785.1'; Kb = ''; Type = 2; BrowseOnly = $false; AutoSelect = $false; Severity = ''; MaxSize = 54000000; MinSize = 0; Downloaded = $false; Classification = 'Drivers'; Description = 'Realtek Semiconductor Corp. Audio driver update released in December 2026.'; Reboot = 2 }
    )
    $hid = @(
        @{ Id = '0f1e2d3c-0000-4000-8000-000000000010'; Title = 'Intel Corporation - Display - 32.0.101.6881'; Kb = ''; Type = 2; BrowseOnly = $false; AutoSelect = $false; Severity = ''; MaxSize = 690000000; MinSize = 0; Downloaded = $false; Classification = 'Drivers'; Description = 'Intel Corporation Display driver update.'; Reboot = 2 }
    )
    $d = (Get-Date).ToUniversalTime()
    $his = @(
        @{ Date = $d.AddDays(-1).AddHours(-3); Title = 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.469.20.0) - Current Channel (Broad)'; Operation = 1; Result = 2; HResult = 0; Id = 'a1'; Description = '' }
        @{ Date = $d.AddDays(-1).AddHours(-4); Title = 'Update for Microsoft Defender Antivirus antimalware platform - KB4052623 (Version 4.18.26110.10) - Current Channel (Broad)'; Operation = 1; Result = 2; HResult = 0; Id = 'a2'; Description = '' }
        @{ Date = $d.AddDays(-2); Title = '9NF8H0H7WMLT-NVIDIACorp.NVIDIAControlPanel'; Operation = 1; Result = 2; HResult = 0; Id = 'a3'; Description = '' }
        @{ Date = $d.AddDays(-2).AddMinutes(-2); Title = 'NVIDIA - Display - 32.0.15.8180'; Operation = 1; Result = 2; HResult = 0; Id = 'a4'; Description = '' }
        @{ Date = $d.AddDays(-6); Title = '2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems (KB5070001)'; Operation = 1; Result = 4; HResult = [int]0x800F0922; Id = 'a5'; Description = '' }
        @{ Date = $d.AddDays(-6).AddMinutes(-30); Title = '2026-12 Cumulative Update for .NET Framework 3.5 and 4.8.1 for Windows 11, version 25H2 for x64 (KB5070999)'; Operation = 1; Result = 2; HResult = 0; Id = 'a6'; Description = '' }
        @{ Date = $d.AddDays(-9); Title = 'Windows Malicious Software Removal Tool x64 - v5.148 (KB890830)'; Operation = 1; Result = 2; HResult = 0; Id = 'a7'; Description = '' }
        @{ Date = $d.AddDays(-12); Title = 'Intel Corporation - Extension - 31.0.101.5592'; Operation = 1; Result = 3; HResult = [int]0x8024200B; Id = 'a8'; Description = '' }
        @{ Date = $d.AddDays(-20); Title = '2026-11 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems (KB5068861)'; Operation = 1; Result = 2; HResult = 0; Id = 'a9'; Description = '' }
        @{ Date = $d.AddDays(-25); Title = 'Update for Windows 11 Version 25H2 for x64-based Systems (KB5066128)'; Operation = 2; Result = 2; HResult = 0; Id = 'a10'; Description = '' }
        @{ Date = $d.AddDays(-30); Title = 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.467.100.0) - Current Channel (Broad)'; Operation = 1; Result = 4; HResult = [int]0x80240034; Id = 'a11'; Description = '' }
    )
    return @{ Updates = $upd; Hidden = $hid; History = $his }
}

function Complete-Check {
    param($Out, [TimeSpan]$Took)
    $script:Checked = $true
    if ($Out.Demo) { $dd = Get-DemoData; if (-not $script:DemoTouched) { $Out.Updates = $dd.Updates; $Out.Hidden = $dd.Hidden } else { $Out.Updates = $script:DemoUpdates; $Out.Hidden = $script:DemoHidden } }
    if (-not $Out.Ok) {
        $code = [int]$Out.Code
        $script:CheckError = if ($code -and [WinUpd.Plain]::Known($code)) { "$([WinUpd.Plain]::Of($code)) ($([WinUpd.Text]::Hex($code)))" } elseif ($code) { "$($Out.Error) ($([WinUpd.Text]::Hex($code)))" } else { [string]$Out.Error }
        Write-AppLog "Check now failed: $($Out.Error) $(if ($code) { [WinUpd.Text]::Hex($code) })"
        Set-Status "Couldn't check: $script:CheckError" 'Bad'
        Update-Lists
        if ($script:Box -and $script:Box.Kind -eq 'check' -and $script:Box.Mode -eq 'busy') {
            Close-ProgressBox -Title "Couldn't check for updates" -Tone 'Bad' -Text "$script:CheckError`n`nClick Check now to try again. If it keeps failing, Repair Windows Update (Settings tab) often fixes it."
        }
        return
    }
    $script:CheckError = ''
    if ($script:DemoMode) { $script:DemoUpdates = @($Out.Updates); $script:DemoHidden = @($Out.Hidden) }
    # Keep what was ticked or unticked by hand, for updates still offered.
    $was = @{}; foreach ($r in $script:Updates) { $was[$r.Id] = $r.Ticked }
    $script:Updates.Clear(); $script:Hidden.Clear()
    $order = @{ Security = 0; Update = 1; Definitions = 2; Optional = 3; Driver = 4 }
    $rows = @(foreach ($u in @($Out.Updates)) { New-UpdateRow $u }) | Sort-Object @{ Expression = { $order[$_.Kind] } }, @{ Expression = { $_.Title } }
    foreach ($r in $rows) { if ($was.ContainsKey($r.Id)) { $r.Ticked = $was[$r.Id] }; $script:Updates.Add($r) }
    foreach ($u in @($Out.Hidden)) { $r = New-UpdateRow $u; $r.Ticked = $false; $script:Hidden.Add($r) }
    $script:Settings.LastCheck = (Get-Date).ToUniversalTime().ToString('o'); Save-AppSetting
    $n = $script:Updates.Count
    Write-AppLog "Check now: $n offered, $($script:Hidden.Count) hidden ($([int]$Took.TotalSeconds) s)."
    Set-Status $(if ($n) { "Windows Update has $(Get-Plural $n 'update' 'updates') for this PC$(if ($script:Hidden.Count) { " (and $($script:Hidden.Count) hidden)" })." } else { "You're up to date: Windows Update has nothing new for this PC." }) 'Good'
    Update-Header
    Update-Lists
    if ($script:Box -and $script:Box.Kind -eq 'check' -and $script:Box.Mode -eq 'busy') {
        if ($n) { Close-ProgressBox -Title "Found $(Get-Plural $n 'update' 'updates')" -Text "$($script:UI.TxtUpdatesSum.Text)`n`nTick the ones you want and click Install." -Seconds 5 }
        else { Close-ProgressBox -Title "You're up to date" -Text 'Windows Update has nothing new for this PC.' -Seconds 5 }
    }
}

function Complete-History {
    param($Out)
    if ($Out.Demo) { $Out.Items = @((Get-DemoData).History) + @($script:DemoHistory) }
    if (-not $Out.Ok) {
        Write-AppLog "History couldn't be read: $($Out.Error)"
        $script:HistoryError = "The history couldn't be read: $($Out.Error)"
        Update-Lists
        return
    }
    $script:HistoryError = ''
    $script:History.Clear()
    $now = Get-Date
    $seenKb = @{}
    $rows = foreach ($e in @($Out.Items)) {
        $h = New-Object WinUpd.HistoryRow
        $when = [DateTime]$e.Date
        $h.When = [DateTime]::SpecifyKind($when, 'Utc').ToLocalTime()
        $h.WhenText = [WinUpd.Text]::When($h.When, $now)
        $title = [string]$e.Title
        if ($title -match '^[0-9A-Z]{12}-(.+)$') { $title = "Store app: $($Matches[1])" }   # Microsoft Store apps that came through Windows Update
        $h.Title = $title
        if ($title -match '\bKB(\d{5,8})\b') { $h.Kb = $Matches[1] }
        $h.UpdateId = [string]$e.Id
        $h.Operation = switch ([int]$e.Operation) { 2 { 'Uninstalled' } 3 { 'Other' } default { 'Installed' } }
        $code = [int]$e.HResult
        switch ([int]$e.Result) {
            2 { $h.Result = $(if ($h.Operation -eq 'Uninstalled') { 'Uninstalled' } else { 'Succeeded' }); $h.Tone = 'Good' }
            3 { $h.Result = 'Succeeded with errors'; $h.Tone = 'Warn'; $h.Reason = [WinUpd.Plain]::Of($code) }
            4 { $h.Result = 'Failed'; $h.Tone = 'Bad'; $h.Reason = $(if ($code) { [WinUpd.Plain]::Of($code) } else { 'Windows didn''t say why.' }) }
            5 { $h.Result = 'Cancelled'; $h.Tone = 'Soft' }
            1 { $h.Result = 'In progress'; $h.Tone = 'Soft' }
            default { $h.Result = 'Not started'; $h.Tone = 'Soft' }
        }
        if ($code) { $h.CodeText = [WinUpd.Text]::Hex($code) }
        $h.Kind = Get-HistoryKind $title
        $h.KindColour = $script:KindColours[$h.Kind]
        $info = @($title, "When: $($h.When.ToString('dddd d MMMM yyyy, HH:mm'))", "What: $($h.Operation)", "Result: $($h.Result)")
        if ($h.Reason) { $info += "Why: $($h.Reason)" }
        if ($h.CodeText) { $info += "Windows' error code: $($h.CodeText)" }
        if ($h.Kb) { $info += "KB$($h.Kb): $($h.KbUrl)" }
        if ($e.Description) { $info += ''; $info += [string]$e.Description }
        $h.Info = $info -join "`n"
        $h
    }
    # Uninstall: on the newest successful install of each KB, not definitions, drivers, the removal tool or Defender.
    foreach ($h in @($rows | Sort-Object When -Descending)) {
        if ($h.Kb -and $h.Operation -eq 'Installed' -and $h.Tone -ne 'Bad' -and $h.Tone -ne 'Soft' -and $h.Kind -notin 'Definitions', 'Driver' -and $h.Title -notmatch 'Malicious Software Removal|Defender|Security platform' -and -not $seenKb.ContainsKey($h.Kb)) {
            $h.CanUninstall = $true; $seenKb[$h.Kb] = $true
        }
        $script:History.Add($h)
    }
    if (-not $script:Jobs.ContainsKey('check') -and -not $script:WorkerJob -and $script:UI.TxtStatus.Text -like 'Reading the update history*') { Set-Status "Read $(Get-Plural $script:History.Count 'entry' 'entries') of update history." }
    Update-Header
    Update-Lists
}

# ---------------------------------------------------------------------------
#  The lists, the tabs and the buttons
# ---------------------------------------------------------------------------
function Get-FindText([string]$Box) { return $script:UI[$Box].Text.Trim().ToLowerInvariant() }

function Update-Lists {
    $ui = $script:UI
    # Updates
    $f = Get-FindText 'TxtFindU'
    $script:ShownU.Clear()
    foreach ($r in $script:Updates) { if (-not $f -or $r.SearchText.Contains($f)) { $script:ShownU.Add($r) } }
    $n = $script:Updates.Count
    $checking = $script:Jobs.ContainsKey('check')
    $ui.TabUpdates.Content = if ($script:Checked) { "Updates ($n)" } else { 'Updates' }
    $ui.TabHidden.Content = if ($script:Checked) { "Hidden ($($script:Hidden.Count))" } else { 'Hidden' }
    $ui.TabHistory.Content = if ($script:History.Count) { "History ($($script:History.Count))" } else { 'History' }
    $ui.TxtUpdatesSum.Text = if ($checking) { 'Checking with Windows Update...' }
                             elseif ($script:CheckError) { "Couldn't check: $script:CheckError" }
                             elseif (-not $script:Checked) { 'Not checked yet.' }
                             else { $s = @(); foreach ($k in 'Security', 'Update', 'Definitions', 'Optional', 'Driver') { $c = @($script:Updates | Where-Object { $_.Kind -eq $k }).Count; if ($c) { $s += "$c $(@{ Security = 'security'; Update = 'other'; Definitions = 'virus definitions'; Optional = 'optional'; Driver = $(if ($c -eq 1) { 'driver' } else { 'drivers' }) }[$k])" } }; if ($n) { "$(Get-Plural $n 'update' 'updates'): $($s -join ', ')." } else { 'Nothing to install.' } }
    $ui.TxtUpdatesSum.Foreground = Get-Brush $(if ($script:CheckError) { 'Bad' } else { 'Soft' })
    $showList = $script:ShownU.Count -gt 0
    $ui.LstUpdates.Visibility = if ($showList) { 'Visible' } else { 'Collapsed' }
    $ui.HeadUpdates.Visibility = if ($n) { 'Visible' } else { 'Collapsed' }
    $ui.EmptyUpdates.Visibility = if ($showList) { 'Collapsed' } else { 'Visible' }
    $ui.EmptyUpdatesIcon.Visibility = if ($script:Checked -and -not $n -and -not $script:CheckError -and -not $checking) { 'Visible' } else { 'Collapsed' }
    $ui.TxtEmptyUpdates.Text = if ($checking) { 'Asking Windows Update what it has for this PC...' }
                               elseif ($script:CheckError) { "Windows Update couldn't be checked.`n$script:CheckError" }
                               elseif (-not $script:Checked) { 'Click Check now to see what Windows Update has for this PC.' }
                               elseif (-not $n) { "You're up to date.`nWindows Update has nothing new for this PC." }
                               else { 'Nothing matches. Clear Find to see every update.' }
    # Hidden
    $f = Get-FindText 'TxtFindH'
    $script:ShownH.Clear()
    foreach ($r in $script:Hidden) { if (-not $f -or $r.SearchText.Contains($f)) { $script:ShownH.Add($r) } }
    $ui.LstHidden.Visibility = if ($script:ShownH.Count) { 'Visible' } else { 'Collapsed' }
    $ui.TxtEmptyHidden.Visibility = if ($script:ShownH.Count) { 'Collapsed' } else { 'Visible' }
    $ui.TxtEmptyHidden.Text = if (-not $script:Checked) { 'Click Check now (Updates tab, or F5) to list the hidden updates.' } elseif ($script:Hidden.Count) { 'Nothing matches. Clear Find to see every hidden update.' } else { 'No updates are hidden. Hide one on the Updates tab to stop Windows offering it.' }
    # History
    $f = Get-FindText 'TxtFindR'
    $show = [string]$ui.CmbShowR.SelectedItem.Tag
    $hideDefs = [bool]$ui.ChkHideDefs.IsChecked
    $script:ShownR.Clear()
    $defs = 0
    foreach ($h in $script:History) {
        if ($hideDefs -and $h.IsDefinition) { $defs++; continue }
        if ($show -eq 'Failed' -and $h.Tone -ne 'Bad' -and $h.Tone -ne 'Warn') { continue }
        if ($show -eq 'Good' -and $h.Tone -ne 'Good') { continue }
        if ($f -and -not $h.SearchText.Contains($f)) { continue }
        $script:ShownR.Add($h)
    }
    $failed = @($script:History | Where-Object { $_.Tone -eq 'Bad' }).Count
    $ui.LstHistory.Visibility = if ($script:ShownR.Count) { 'Visible' } else { 'Collapsed' }
    $ui.TxtEmptyHistory.Visibility = if ($script:ShownR.Count) { 'Collapsed' } else { 'Visible' }
    $ui.TxtEmptyHistory.Text = if ($script:Jobs.ContainsKey('history') -and -not $script:History.Count) { 'Reading the update history...' }
                               elseif ($script:HistoryError) { $script:HistoryError }
                               elseif (-not $script:History.Count) { 'Windows Update has no history on this PC yet (after Repair, it starts again).' }
                               else { 'Nothing matches. Clear Find, or show Everything.' }
    $ui.TxtHistorySum.Text = if ($script:History.Count) { "$(Get-Plural $script:History.Count 'entry' 'entries') in all$(if ($failed) { ", $failed failed" })$(if ($hideDefs -and $defs) { "; $defs virus definition $(if ($defs -eq 1) { 'update' } else { 'updates' }) left out" }). Hover over a row for everything about it." } else { '' }
    Update-Buttons
}

function Update-Buttons {
    $ui = $script:UI
    $busy = [bool]$script:WorkerJob
    $ticked = @($script:Updates | Where-Object { $_.Ticked }).Count
    $ui.TxtInstall.Text = if ($ticked) { "Install $ticked ticked" } else { 'Install' }
    $ui.BtnInstall.IsEnabled = $ticked -gt 0 -and -not $busy -and -not $script:Jobs.ContainsKey('check')
    $ui.BtnHideTicked.IsEnabled = $ticked -gt 0 -and -not $busy
    $ui.BtnTickAll.IsEnabled = $script:Updates.Count -gt 0; $ui.BtnUntickAll.IsEnabled = $script:Updates.Count -gt 0
    $ui.BarUpdates.Visibility = if ($script:Updates.Count) { 'Visible' } else { 'Collapsed' }
    $ui.BtnUnhideTicked.IsEnabled = @($script:Hidden | Where-Object { $_.Ticked }).Count -gt 0 -and -not $busy
    foreach ($b in 'BtnPause', 'BtnRepair') { $ui[$b].IsEnabled = -not $busy }
    $ui.BtnResume.IsEnabled = -not $busy -and [bool](Get-PauseEnd)
    $ui.BtnCheck.IsEnabled = -not $script:Jobs.ContainsKey('check') -and -not $busy
    $ui.LstHistory.IsEnabled = $true
}

function Select-Tab([string]$Name) {
    $ui = $script:UI
    foreach ($t in 'Updates', 'Hidden', 'History', 'Settings') {
        $ui["Tab$t"].Tag = if ($t -eq $Name) { 'on' } else { $null }
        $ui["Page$t"].Visibility = if ($t -eq $Name) { 'Visible' } else { 'Collapsed' }
    }
    $script:Settings.Tab = $Name
}

# ---------------------------------------------------------------------------
#  The admin part: a second copy of this script, elevated, for one job
# ---------------------------------------------------------------------------
function Start-WorkerJob {
    <# Returns $true if the job started. -What is said in the status bar while it works. #>
    param([Parameter(Mandatory)][string]$Action, [object[]]$Rows = @(), [int]$Weeks = 0, [string]$Kb = '', [Parameter(Mandatory)][string]$What)
    if ($script:WorkerJob) { Set-Status 'Something is already being done as admin. Wait for it to finish.' 'Warn'; return $false }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
    $jobPath = Join-Path $script:JobsDir "job-$stamp.json"
    $statusPath = Join-Path $script:JobsDir "status-$stamp.json"
    $cancelPath = Join-Path $script:JobsDir "stop-$stamp.txt"
    $job = [ordered]@{
        Action = $Action; Ids = @($Rows | ForEach-Object { $_.Id }); Titles = @($Rows | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Title = $_.Title; Bytes = $_.Bytes } })
        Weeks = $Weeks; Kb = $Kb; Status = $statusPath; Cancel = $cancelPath; Log = $script:LogPath; Demo = $script:DemoMode
    }
    [IO.File]::WriteAllText($jobPath, (ConvertTo-Json -InputObject ([pscustomobject]$job) -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-Worker', "`"$jobPath`"")
    # The demo and an app already run as admin need no question; otherwise Windows asks (UAC).
    $elevate = -not $script:DemoMode -and -not (Test-Admin)
    Write-AppLog "Asking for admin: $Action$(if ($Rows.Count) { " - $(@($Rows | ForEach-Object { $_.Title }) -join '; ')" })$(if ($Weeks) { " - $Weeks weeks" })$(if ($Kb) { " - KB$Kb" })"
    Set-Status "$What Windows asks for admin first..."
    Open-ProgressBox -Kind $Action -Title $What.TrimEnd('.') -Name $(if ($elevate) { 'Windows asks for admin first...' } else { 'Starting...' }) -Stoppable:($Action -eq 'install' -and $Rows.Count -gt 1)
    # Draw the box now: Windows' admin question holds this window up until it's answered.
    try { $script:Window.Dispatcher.Invoke([Action] {}, [Windows.Threading.DispatcherPriority]::Render) } catch { Write-Verbose 'not drawn yet' }
    try {
        $proc = if ($elevate) { Start-Process -FilePath $ps -ArgumentList $argList -Verb RunAs -WindowStyle Hidden -PassThru }
                else { Start-Process -FilePath $ps -ArgumentList $argList -WindowStyle Hidden -PassThru }
    } catch {
        Remove-Item -LiteralPath $jobPath -Force -ErrorAction SilentlyContinue
        $msg = if ($_.Exception.Message -match 'cancel') { 'You said No to admin, so nothing was changed.' } else { "The admin part couldn't start: $($_.Exception.Message)" }
        Write-AppLog $msg
        Set-Status $msg 'Warn'
        Close-ProgressBox -Title 'Nothing was changed' -Text $msg -Tone 'Warn'
        return $false
    }
    $script:WorkerJob = @{ Process = $proc; Action = $Action; Status = $statusPath; Cancel = $cancelPath; Job = $jobPath; What = $What; Started = Get-Date }
    $ui = $script:UI
    $ui.PanelBusy.Visibility = 'Visible'; $ui.BarBusy.IsIndeterminate = $false; $ui.BarBusy.Value = 0
    $ui.BtnStop.Visibility = if ($Action -eq 'install' -and $Rows.Count -gt 1) { 'Visible' } else { 'Collapsed' }
    $ui.BtnStop.IsEnabled = $true
    Set-Status $What
    Update-Buttons
    return $true
}

function Read-WorkerStatus([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Watch-Worker {
    $w = $script:WorkerJob
    if (-not $w) { return }
    $ui = $script:UI
    $st = Read-WorkerStatus $w.Status
    # The file is replaced a few times a second; if it couldn't be read just now, keep the last one.
    if ($st) { $w.Last = $st } elseif ($w.Last) { $st = $w.Last }
    if ($st -and $st.State -eq 'running') {
        $ui.BarBusy.IsIndeterminate = [bool]$st.Indeterminate
        $ui.BarBusy.Value = [double]$st.Percent
        if ($st.Step) { Set-Status "$($st.Step)$(if ($w.Action -eq 'install' -and [int]$st.ItemPercent -ge 0 -and $st.Phase) { " ($($st.ItemPercent)%)" })..." }
        Update-ProgressBox -St $st -Action $w.Action
    } elseif (-not $st) { Update-ProgressBox -St $null -Action $w.Action }
    $exited = $false
    try { $exited = $w.Process.HasExited } catch { $exited = $true }
    if (-not $exited -and -not ($st -and $st.State -in 'done', 'failed')) { return }
    if (-not $exited) { try { [void]$w.Process.WaitForExit(3000) } catch { Write-Verbose 'gone' } }
    $st = Read-WorkerStatus $w.Status
    $script:WorkerJob = $null
    $ui.PanelBusy.Visibility = 'Collapsed'; $ui.BtnStop.Visibility = 'Collapsed'
    foreach ($p in $w.Job, $w.Status, $w.Cancel) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    Complete-Worker -Action $w.Action -Status $st
    Update-Buttons
    Show-Busy
}

function Complete-Worker {
    param([string]$Action, $Status)
    if (-not $Status) {
        Write-AppLog "The admin part stopped without saying how it went ($Action)."
        Set-Status 'The admin part stopped without saying how it went. The log may say more (About shows where it is).' 'Bad'
        Close-ProgressBox -Title 'It stopped without saying how it went' -Tone 'Bad' -Text "The log may say more: $script:LogPath"
        Start-Check -Quiet; Start-History
        return
    }
    $results = @($Status.Results)
    if ($Status.Reboot) { $script:RestartLater = $false; if ($script:DemoMode) { $script:DemoReboot = $true } }
    if ($Status.State -eq 'failed') {
        Set-Status "Couldn't $Action`: $($Status.Message)" 'Bad'
        Close-ProgressBox -Title "That didn't work" -Tone 'Bad' -Text ([string]$Status.Message)
    } else {
        switch ($Action) {
            'install' {
                $good = @($results | Where-Object { $_.Ok }); $bad = @($results | Where-Object { -not $_.Ok })
                if ($script:DemoMode) { Set-DemoAfter -Action 'install' -Results $results }
                $msg = "$(Get-Plural $good.Count 'update' 'updates') installed$(if ($bad.Count) { ", $($bad.Count) failed" })."
                if ($Status.Message) { $msg += " $($Status.Message)" }
                if ($Status.Reboot) { $msg += ' Restart to finish.' }
                $tone = if ($bad.Count) { 'Bad' } elseif ($Status.Message) { 'Warn' } else { 'Good' }
                Set-Status $msg $(if ($tone -eq 'Good' -and $Status.Reboot) { 'Warn' } else { $tone })
                # "Done: 2 installed, restart needed", and each one's result underneath.
                $head = "Done: $($good.Count) installed$(if ($bad.Count) { ", $($bad.Count) failed" })$(if ($Status.Message -match 'Stopped') { ', stopped when asked' })$(if ($Status.Reboot) { ', restart needed' })"
                $lines = foreach ($x in $results) {
                    if ($x.Ok) { "$([char]0x2713)  $($x.Title)" }
                    else { "$([char]0x2717)  $($x.Title)`n     $(if ($x.Code) { "$([WinUpd.Plain]::Of([int]$x.Code)) ($([WinUpd.Text]::Hex([int]$x.Code)))" } else { $x.Text })" }
                }
                $tail = if ($Status.Reboot) { "`n`nRestart when it suits you: Restart now is in the yellow bar at the top." } else { '' }
                Close-ProgressBox -Title $head -Tone $tone -Seconds 10 -Text "$($lines -join "`n")$tail"
            }
            { $_ -in 'hide', 'unhide' } {
                if ($script:DemoMode) { Set-DemoAfter -Action $Action -Results $results }
                $n = @($results | Where-Object { $_.Ok }).Count
                Set-Status "$(Get-Plural $n 'update' 'updates') $(if ($Action -eq 'hide') { 'hidden: Windows won''t offer them now' } else { 'unhidden: Windows offers them again' })." 'Good'
                Close-ProgressBox -Title "Done: $(Get-Plural $n 'update' 'updates') $(if ($Action -eq 'hide') { 'hidden' } else { 'unhidden' })" -Seconds 5 `
                    -Text $(if ($Action -eq 'hide') { "Windows won't offer $(if ($n -eq 1) { 'it' } else { 'them' }) now. $(if ($n -eq 1) { 'It''s' } else { 'They''re' }) on the Hidden tab." } else { 'Windows offers them again: they are back on the Updates tab.' })
            }
            { $_ -in 'pause', 'resume' } {
                if ($script:DemoMode) { $script:Settings.DemoPause = if ($Action -eq 'pause') { (Get-Date).ToUniversalTime().AddDays(7 * [int]$script:Settings.PauseWeeks).ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' }; Save-AppSetting }
                Set-Status $Status.Message 'Good'
                Close-ProgressBox -Title $(if ($Action -eq 'pause') { 'Done: updates paused' } else { 'Done: updates resumed' }) -Text ([string]$Status.Message) -Seconds 5
            }
            'uninstall' {
                $r = @($results)[0]
                Set-Status $r.Text $(if ($r.Ok) { 'Good' } else { 'Warn' })
                if ($r.Ok) { Close-ProgressBox -Title "Done: $($r.Title) uninstalled$(if ($Status.Reboot) { ', restart needed' })" -Tone $(if ($Status.Reboot) { 'Warn' } else { 'Good' }) -Text $r.Text }
                else { Close-ProgressBox -Title "$($r.Title) wasn't removed" -Tone 'Warn' -Text $r.Text }
            }
            'repair' {
                $ok = $Status.Tone -eq 'Good'
                Set-Status "Repair finished. $($Status.Message) Check now to find updates again." $(if ($ok) { 'Good' } else { 'Warn' })
                Close-ProgressBox -Title $(if ($ok) { 'Done: Windows Update repaired' } else { 'Repair finished, with problems' }) -Tone $(if ($ok) { 'Good' } else { 'Warn' }) -Seconds 0 `
                    -Text "$($Status.Message)`n`nClick Check now to find updates again. The old folders (ending .old-$((Get-Date).ToString('yyyyMMdd'))...) can be deleted once updates install normally."
            }
        }
    }
    Update-Header
    if ($Action -in 'install', 'hide', 'unhide', 'repair') { Start-Check -Quiet }
    if ($Action -in 'install', 'uninstall', 'repair') { Start-History }
    Update-Lists
}

function Set-DemoAfter {
    <# -Demo only: what a pretend install, hide or unhide would have changed. #>
    param([string]$Action, [object[]]$Results)
    $ids = @($Results | Where-Object { $_.Ok } | ForEach-Object { [string]$_.Id })
    if (-not $script:DemoTouched) { $dd = Get-DemoData; $script:DemoUpdates = $dd.Updates; $script:DemoHidden = $dd.Hidden }
    $script:DemoTouched = $true
    switch ($Action) {
        'install' {
            foreach ($u in @($script:DemoUpdates | Where-Object { $ids -contains $_.Id })) {
                $script:DemoHistory = @(@{ Date = (Get-Date).ToUniversalTime(); Title = $u.Title; Operation = 1; Result = 2; HResult = 0; Id = $u.Id; Description = '' }) + @($script:DemoHistory)
            }
            $script:DemoUpdates = @($script:DemoUpdates | Where-Object { $ids -notcontains $_.Id })
        }
        'hide' { $script:DemoHidden = @($script:DemoHidden) + @($script:DemoUpdates | Where-Object { $ids -contains $_.Id }); $script:DemoUpdates = @($script:DemoUpdates | Where-Object { $ids -notcontains $_.Id }) }
        'unhide' { $script:DemoUpdates = @($script:DemoUpdates) + @($script:DemoHidden | Where-Object { $ids -contains $_.Id }); $script:DemoHidden = @($script:DemoHidden | Where-Object { $ids -notcontains $_.Id }) }
    }
}
$script:DemoHistory = @()

function Invoke-Install {
    $rows = @($script:Updates | Where-Object { $_.Ticked })
    if (-not $rows.Count) { return }
    [void](Start-WorkerJob -Action 'install' -Rows $rows -What "Installing $(Get-Plural $rows.Count 'update' 'updates').")
}

function Invoke-HideRows {
    param([object[]]$Rows, [switch]$Unhide)
    $Rows = @($Rows | Where-Object { $_ })
    if (-not $Rows.Count) { return }
    $act = if ($Unhide) { 'unhide' } else { 'hide' }
    [void](Start-WorkerJob -Action $act -Rows $Rows -What "$(if ($Unhide) { 'Unhiding' } else { 'Hiding' }) $(Get-Plural $Rows.Count 'update' 'updates').")
}

function Invoke-Uninstall($Row) {
    if (-not $Row -or -not $Row.Kb) { return }
    $q = "Uninstall KB$($Row.Kb)?`n`n$($Row.Title)`n`nWindows asks for admin, then Windows' own update remover (wusa) asks once more and removes it. Most updates need a restart afterwards.`n`nSome updates can't be removed this way (most cumulative updates since 2021 are permanent): if so, it says so and nothing changes."
    if (-not (Show-AppMessage $q -Title "Uninstall - $script:AppName" -YesText 'Uninstall' -NoText 'Cancel')) { return }
    [void](Start-WorkerJob -Action 'uninstall' -Kb $Row.Kb -What "Uninstalling KB$($Row.Kb).")
}

function Invoke-Repair {
    $sd = Join-Path $env:SystemRoot 'SoftwareDistribution'
    $q = "Repair Windows Update?`n`nAs admin, it will:`n$([char]0x2022)  stop Windows Update, BITS and Cryptographic Services`n$([char]0x2022)  rename $sd and $env:SystemRoot\System32\catroot2, adding .old- and today's date and time (nothing is deleted)`n$([char]0x2022)  start the services again`n`nAfterwards updates are downloaded again from scratch, and the update history (here and in Settings) starts again from now. Anything half-downloaded is fetched again."
    if (-not (Show-AppMessage $q -Title "Repair - $script:AppName" -YesText 'Repair' -NoText 'Cancel')) { return }
    [void](Start-WorkerJob -Action 'repair' -What 'Repairing Windows Update.')
}

function Invoke-Restart {
    if (-not (Show-AppMessage "Restart the PC now?`n`nSave your work and close your programs first." -Title "Restart - $script:AppName" -YesText 'Restart now' -NoText 'Cancel')) { return }
    Write-AppLog 'Restart now.'
    if ($script:DemoMode) { Set-Status 'Demo: the PC would restart now.' 'Warn'; $script:DemoReboot = $false; Update-Header; return }
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\shutdown.exe') -ArgumentList '/r', '/t', '0' -WindowStyle Hidden
}

function Get-ClickedRow($e, [string]$Type) {
    $b = $e.OriginalSource
    if ($b -isnot [Windows.Controls.Button] -or -not $b.DataContext -or $b.DataContext.GetType().FullName -ne $Type) { return $null }
    return @{ Button = $b; Row = $b.DataContext }
}
#endregion SCREEN

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion$(if ($script:DemoMode) { ' (demo: nothing real is changed)' })"   # name and version, so the title bar always shows which build is running
    $ui = @{}
    foreach ($n in 'FactChecked', 'FactInstalled', 'FactRestart', 'FactRestartDot', 'FactPaused', 'BtnHelp', 'BtnAbout', 'ImgLogo', 'TxtWindows',
                   'TabUpdates', 'TabHidden', 'TabHistory', 'TabSettings', 'PanelRestart', 'BtnRestartNow', 'BtnRestartLater', 'TxtRestart',
                   'PageUpdates', 'TxtFindU', 'HintFindU', 'BtnClearU', 'BtnCheck', 'TxtUpdatesSum', 'BarUpdates', 'BtnHideTicked', 'BtnInstall', 'TxtInstall',
                   'BtnTickAll', 'BtnUntickAll', 'HeadUpdates', 'LstUpdates', 'EmptyUpdates', 'EmptyUpdatesIcon', 'TxtEmptyUpdates',
                   'PageHidden', 'TxtFindH', 'HintFindH', 'BtnClearH', 'TxtHiddenSum', 'BtnUnhideTicked', 'LstHidden', 'TxtEmptyHidden',
                   'PageHistory', 'TxtFindR', 'HintFindR', 'BtnClearR', 'BtnHistory', 'CmbShowR', 'ChkHideDefs', 'TxtHistorySum', 'LstHistory', 'TxtEmptyHistory',
                   'PageSettings', 'TxtPauseState', 'CmbWeeks', 'BtnPause', 'BtnResume', 'BtnRepair', 'BtnOpenWu', 'RbSystem', 'RbLight', 'RbDark', 'ChkCheckOnStart', 'BtnSave', 'TxtSaved',
                   'PanelBusy', 'BtnStop', 'BarBusy', 'TxtAdmin', 'TxtStatus',
                   'PanelProgress', 'BtnPgHide', 'PgBadge', 'PgGlyph', 'PgTitle', 'PgStep', 'PgBusy', 'PgName', 'PgItemPct', 'PgPhase', 'PgBarItem',
                   'PgAllPanel', 'PgAllPct', 'PgAllText', 'PgBarAll', 'PgNote', 'PgDone', 'PgResult', 'BtnPgStop', 'BtnPgOk') {
        $ui[$n] = $window.FindName($n)
        if (-not $ui[$n]) { throw "The window has no $n." }
    }
    $script:UI = $ui
    $ui.ImgLogo.Source = Get-AssetImage 'Windows-Updates.png'
    $ui.TxtWindows.Text = Get-WindowsText
    $ui.LstUpdates.ItemsSource = $script:ShownU
    $ui.LstHidden.ItemsSource = $script:ShownH
    $ui.LstHistory.ItemsSource = $script:ShownR
    $ui.ChkHideDefs.IsChecked = [bool]$script:Settings.HideDefs
    $ui.CmbWeeks.SelectedIndex = [int]$script:Settings.PauseWeeks - 1
    $ui.ChkCheckOnStart.IsChecked = [bool]$script:Settings.CheckOnStart
    switch ($script:Settings.Look) { 'Light' { $ui.RbLight.IsChecked = $true } 'Dark' { $ui.RbDark.IsChecked = $true } default { $ui.RbSystem.IsChecked = $true } }
    $ui.TxtAdmin.Text = if ($script:DemoMode) { 'Demo: pretend updates, nothing real is changed' } elseif (Test-Admin) { 'Running as admin' } else { 'Checking needs no admin; installing asks for it' }

    # Where the window was last (kept on screen).
    if ($script:Settings.Window -match '^(-?\d+),(-?\d+),(\d+),(\d+),([01])$') {
        $l = [double]$Matches[1]; $t = [double]$Matches[2]; $wd = [double]$Matches[3]; $ht = [double]$Matches[4]
        $vl = [Windows.SystemParameters]::VirtualScreenLeft; $vt = [Windows.SystemParameters]::VirtualScreenTop
        $vw = [Windows.SystemParameters]::VirtualScreenWidth; $vh = [Windows.SystemParameters]::VirtualScreenHeight
        if ($wd -ge $window.MinWidth -and $ht -ge $window.MinHeight -and $l + 100 -lt $vl + $vw -and $t + 50 -lt $vt + $vh -and $l + $wd -gt $vl + 100 -and $t -ge $vt - 10) {
            $window.WindowStartupLocation = 'Manual'
            $window.Left = $l; $window.Top = $t; $window.Width = [Math]::Min($wd, $vw); $window.Height = [Math]::Min($ht, $vh)
            if ($Matches[5] -eq '1') { $window.WindowState = 'Maximized' }
        }
    }
    $work = [Windows.SystemParameters]::WorkArea
    $window.Width = [Math]::Min($window.Width, $work.Width); $window.Height = [Math]::Min($window.Height, $work.Height)

    # Tabs.
    foreach ($t in 'Updates', 'Hidden', 'History', 'Settings') {
        $ui["Tab$t"].Add_Click({ Invoke-Safely { Select-Tab ($this.Name -replace '^Tab', '') } })
    }
    Select-Tab $script:Settings.Tab

    # The Find boxes, each with its Clear button.
    foreach ($k in 'U', 'H', 'R') {
        $box = $ui["TxtFind$k"]; $box.Tag = $k
        $box.Add_TextChanged({
                $kk = [string]$this.Tag
                $has = [bool]$this.Text
                $script:UI["HintFind$kk"].Visibility = $(if ($has) { 'Collapsed' } else { 'Visible' })
                $script:UI["BtnClear$kk"].IsEnabled = $has
                Invoke-Safely { Update-Lists }
            })
        $box.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $s.Text) { $s.Clear(); $e.Handled = $true } })
        $clr = $ui["BtnClear$k"]; $clr.Tag = $k
        $clr.Add_Click({ $b = $script:UI["TxtFind$([string]$this.Tag)"]; $b.Clear(); [void]$b.Focus() })
    }

    # Header buttons and the restart bar.
    $ui.BtnHelp.Add_Click({ Invoke-Safely { Show-Help -Topic $(switch ($script:Settings.Tab) { 'Hidden' { 'Hidden' } 'History' { 'History' } 'Settings' { 'Settings & repair' } default { 'Getting started' } }) } })
    $ui.BtnAbout.Add_Click({ Invoke-Safely { Show-About -Owner $window } })
    $ui.BtnRestartNow.Add_Click({ Invoke-Safely { Invoke-Restart } })
    $ui.BtnRestartLater.Add_Click({ $script:RestartLater = $true; $ui.PanelRestart.Visibility = 'Collapsed'; Set-Status 'Restart when it suits you: the header still says a restart is pending.' })

    # Updates tab.
    $ui.BtnCheck.Add_Click({ Invoke-Safely { Start-Check } })
    $ui.BtnInstall.Add_Click({ Invoke-Safely { Invoke-Install } })
    $ui.BtnHideTicked.Add_Click({ Invoke-Safely { Invoke-HideRows -Rows @($script:Updates | Where-Object { $_.Ticked }) } })
    $ui.BtnTickAll.Add_Click({ foreach ($r in $script:ShownU) { $r.Ticked = $true }; Update-Buttons })
    $ui.BtnUntickAll.Add_Click({ foreach ($r in $script:ShownU) { $r.Ticked = $false }; Update-Buttons })
    $ui.BtnStop.Add_Click({ Invoke-Safely { Request-WorkerStop } })

    # The progress box: Stop after this one, Hide while it works, OK on the result (which goes by itself
    # after a few seconds when all went well).
    $script:BoxTimer = New-Object Windows.Threading.DispatcherTimer
    $script:BoxTimer.Add_Tick({ Invoke-Safely { Hide-ProgressBox } })
    $ui.BtnPgStop.Add_Click({ Invoke-Safely { Request-WorkerStop } })
    $ui.BtnPgHide.Add_Click({ Invoke-Safely { Hide-ProgressBox } })
    $ui.BtnPgOk.Add_Click({ Invoke-Safely { Hide-ProgressBox } })
    foreach ($lst in $ui.LstUpdates, $ui.LstHidden, $ui.LstHistory) {
        $lst.AddHandler([Windows.Documents.Hyperlink]::RequestNavigateEvent, [Windows.Navigation.RequestNavigateEventHandler] {
                param($s, $e)
                $e.Handled = $true
                Invoke-Safely { if ($e.Uri.AbsoluteUri -like 'https://support.microsoft.com/*') { Start-Process $e.Uri.AbsoluteUri } }
            })
    }
    foreach ($lst in $ui.LstUpdates, $ui.LstHidden) {
        $lst.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler] {
                param($s, $e)
                if ($e.OriginalSource -is [Windows.Controls.CheckBox]) { Update-Buttons; return }
                $c = Get-ClickedRow $e 'WinUpd.Row'
                if (-not $c) { return }
                $e.Handled = $true
                $row = $c.Row
                Invoke-Safely { if ($c.Button.Tag -eq 'hide') { Invoke-HideRows -Rows @($row) } else { Invoke-HideRows -Rows @($row) -Unhide } }
            })
        $lst.Add_PreviewKeyDown({
                param($s, $e)
                if ($e.Key -eq 'Space' -and $s.SelectedItems.Count -and $e.OriginalSource -isnot [Windows.Controls.Primitives.ButtonBase]) {
                    $e.Handled = $true
                    $on = -not (@($s.SelectedItems)[0].Ticked)
                    foreach ($r in @($s.SelectedItems)) { $r.Ticked = $on }
                    Update-Buttons
                }
            })
    }

    # Hidden tab.
    $ui.BtnUnhideTicked.Add_Click({ Invoke-Safely { Invoke-HideRows -Rows @($script:Hidden | Where-Object { $_.Ticked }) -Unhide } })

    # History tab.
    $ui.BtnHistory.Add_Click({ Invoke-Safely { Start-History } })
    $ui.CmbShowR.Add_SelectionChanged({ if ($script:Started) { Invoke-Safely { Update-Lists } } })
    $ui.ChkHideDefs.Add_Click({ $script:Settings.HideDefs = [bool]$ui.ChkHideDefs.IsChecked; Save-AppSetting; Invoke-Safely { Update-Lists } })
    $ui.LstHistory.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler] {
            param($s, $e)
            $c = Get-ClickedRow $e 'WinUpd.HistoryRow'
            if (-not $c) { return }
            $e.Handled = $true
            $row = $c.Row
            Invoke-Safely { Invoke-Uninstall $row }
        })

    # Settings tab.
    $ui.CmbWeeks.Add_SelectionChanged({ if ($ui.CmbWeeks.SelectedItem) { $script:Settings.PauseWeeks = [int]$ui.CmbWeeks.SelectedItem.Tag; Save-AppSetting } })
    $ui.BtnPause.Add_Click({
            Invoke-Safely {
                $wk = [int]$ui.CmbWeeks.SelectedItem.Tag
                [void](Start-WorkerJob -Action 'pause' -Weeks $wk -What "Pausing updates for $(Get-Plural $wk 'week' 'weeks').")
            }
        })
    $ui.BtnResume.Add_Click({ Invoke-Safely { [void](Start-WorkerJob -Action 'resume' -What 'Resuming updates.') } })
    $ui.BtnRepair.Add_Click({ Invoke-Safely { Invoke-Repair } })
    $ui.BtnOpenWu.Add_Click({ Invoke-Safely { Start-Process 'ms-settings:windowsupdate' } })
    $ui.BtnSave.Add_Click({
            Invoke-Safely {
                $look = if ($ui.RbLight.IsChecked) { 'Light' } elseif ($ui.RbDark.IsChecked) { 'Dark' } else { 'System' }
                $changed = $look -ne $script:Settings.Look
                $script:Settings.Look = $look
                $script:Settings.CheckOnStart = [bool]$ui.ChkCheckOnStart.IsChecked
                Save-AppSetting
                $ui.TxtSaved.Text = "Saved.$(if ($changed) { ' The look changes from the next start.' })"
            }
        })

    $window.Add_PreviewKeyDown({
            param($s, $e)
            $ctrl = [Windows.Input.Keyboard]::Modifiers -eq 'Control'
            # Esc hides the progress box (or closes its result); Enter closes the result too.
            $boxUp = $ui.PanelProgress.Visibility -eq 'Visible'
            if ($boxUp -and ($e.Key -eq 'Escape' -or ($e.Key -eq 'Return' -and $script:Box -and $script:Box.Mode -eq 'done'))) { $e.Handled = $true; Hide-ProgressBox; return }
            if ($e.Key -eq 'F1') { $e.Handled = $true; $ui.BtnHelp.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
            elseif ($e.Key -eq 'F5') { $e.Handled = $true; Invoke-Safely { Select-Tab 'Updates'; Start-Check } }
            elseif ($ctrl -and $e.Key -in 'D1', 'NumPad1') { $e.Handled = $true; Select-Tab 'Updates' }
            elseif ($ctrl -and $e.Key -in 'D2', 'NumPad2') { $e.Handled = $true; Select-Tab 'Hidden' }
            elseif ($ctrl -and $e.Key -in 'D3', 'NumPad3') { $e.Handled = $true; Select-Tab 'History' }
            elseif ($ctrl -and $e.Key -in 'D4', 'NumPad4') { $e.Handled = $true; Select-Tab 'Settings' }
            elseif ($ctrl -and $e.Key -eq 'F') {
                $box = switch ($script:Settings.Tab) { 'Hidden' { $ui.TxtFindH } 'History' { $ui.TxtFindR } default { $ui.TxtFindU } }
                if ($script:Settings.Tab -eq 'Settings') { Select-Tab 'Updates' }
                $e.Handled = $true; [void]$box.Focus(); $box.SelectAll()
            }
        })

    # Background work and the admin part are checked a few times a second.
    $script:Timer = New-Object Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:Timer.Add_Tick({
            # A message shown from here runs its own loop, in which this timer keeps ticking: no second go meanwhile.
            if ($script:InTick) { return }
            $script:InTick = $true
            try { Invoke-Safely { Watch-BgJobs; Watch-Worker } } finally { $script:InTick = $false }
        })

    $window.Add_ContentRendered({
            Invoke-Safely {
                $script:Started = $true
                Update-Header
                Update-Lists
                $script:Timer.Start()
                Start-History
                if ($script:Settings.CheckOnStart) { Start-Check } else { Set-Status 'Click Check now (F5) to see what Windows Update has for this PC.' }
            }
        })
    $window.Add_Closing({
            param($s, $e)
            if ($script:WorkerJob) {
                if (-not (Show-AppMessage "$($script:WorkerJob.What.TrimEnd('.')) is still going, as admin. It carries on by itself if you close this window (the log says how it went). Close anyway?" -YesText 'Close' -NoText 'Keep open')) { $e.Cancel = $true; return }
            }
            $b = $window.RestoreBounds
            if ($b.Width -gt 0 -and $b.Height -gt 0 -and -not [double]::IsInfinity($b.Width)) {
                $script:Settings.Window = '{0},{1},{2},{3},{4}' -f [int]$b.Left, [int]$b.Top, [int]$b.Width, [int]$b.Height, $(if ($window.WindowState -eq 'Maximized') { 1 } else { 0 })
            }
            Save-AppSetting
            $script:Timer.Stop()
            # A check still going is left: Windows Update's search can't be stopped half-way, so the
            # app doesn't wait for it (see after ShowDialog).
            foreach ($j in @($script:Jobs.Values)) { try { [void]$j.PS.BeginStop($null, $null) } catch { Write-Verbose 'stopping' } }
        })
    if ($env:WU_SELFTEST -and (Test-Path -LiteralPath $env:WU_SELFTEST)) { . $env:WU_SELFTEST }   # tests only (tools\Test-Start.ps1, not in the release)
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir$(if ($script:DemoMode) { ' (demo)' })$(if (Test-Admin) { ' (as admin)' })"
    [void]$window.ShowDialog()
    # A background search still running would keep PowerShell open with no window: end the process.
    if ($script:Jobs.Count) { Write-AppLog 'Closed while a check was still going.'; [Environment]::Exit(0) }
} catch {
    $inner = $_.Exception.InnerException
    $where = if ($inner -and $inner.ErrorRecord) { $inner.ErrorRecord.InvocationInfo.PositionMessage + ' ' + $inner.ErrorRecord.ScriptStackTrace } else { $_.InvocationInfo.PositionMessage }
    Write-AppLog "Error: $($_.Exception.Message) $where"
    [void](Show-AppMessage "$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogPath" -Owner $null)
    exit 1
}
