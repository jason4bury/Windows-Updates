<#
.SYNOPSIS
    Start tests for Windows Updates. Nothing real is installed, hidden, paused, uninstalled or repaired.

.DESCRIPTION
    1. Checks every script parses.
    2. Starts the app with -Demo (made-up updates; the admin part pretends and asks for no admin), in a
       temporary data folder, light and then dark. A self-test hook goes through the tabs, ticks and unticks,
       uses Find and Clear, runs a pretend Install, Hide, Unhide, Pause, Resume and Repair through the real
       worker plumbing, and saves screenshots of each tab to docs\screenshots (made-up data only).
    3. Checks the log for errors and that each pretend job finished.

    -Real starts the real app (not the demo) in a temporary data folder and lets it do a real Check now and
    read the real history, then closes it. That only reads Windows Update; it never changes anything (the
    self-test never clicks Install, Hide, Pause, Repair or Uninstall in that mode).

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>
[CmdletBinding()]
param([switch]$Real, [switch]$NoShots)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$app = Join-Path $root 'src\Windows-Updates.ps1'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$fail = 0
function Write-Result([bool]$Ok, [string]$Text) { if ($Ok) { Write-Output "  ok    $Text" } else { Write-Output "  FAIL  $Text"; $script:fail++ } }

Write-Output 'Parsing'
foreach ($f in Get-ChildItem (Join-Path $root 'src'), (Join-Path $root 'tools') -Filter *.ps1) {
    $t = $null; $e = $null
    [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$t, [ref]$e)
    Write-Result ($e.Count -eq 0) "$($f.Name)$(if ($e.Count) { ": $($e[0].Message) (line $($e[0].Extent.StartLineNumber))" })"
}

$shots = Join-Path $root 'docs\screenshots'
$hook = Join-Path $env:TEMP "wu-selftest-$PID.ps1"
@'
# Dot-sourced by Windows-Updates.ps1 before the window opens (tests only).
$script:TestStep = 0
$script:TestWait = 0
$script:TestShots = $env:WU_TEST_SHOTS
$script:TestReal = $env:WU_TEST_REAL -eq '1'
function Save-TestShot([string]$Name, [switch]$KeepBox) {
    if (-not $script:TestShots) { return }
    if (-not $KeepBox) { Hide-ProgressBox }
    $w = $script:Window
    $w.UpdateLayout()
    $c = $w.Content
    $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]($c.ActualWidth * 2)), ([int]($c.ActualHeight * 2)), 192, 192, ([Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($c)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [IO.File]::Create((Join-Path $script:TestShots "$Name.png")); $enc.Save($fs); $fs.Close()
    Write-AppLog "TEST shot $Name"
}
function Test-Idle { return -not $script:Jobs.Count -and -not $script:WorkerJob }
# While something is going: what the progress box shows (once each), and the longest gap between
# ticks of a 50 ms timer (the window staying responsive while the admin part works).
$script:TestSeen = @{}
$script:TestGap = 0; $script:TestLast = $null
$script:GapTimer = New-Object Windows.Threading.DispatcherTimer
$script:GapTimer.Interval = [TimeSpan]::FromMilliseconds(50)
$script:GapTimer.Add_Tick({
    $now = Get-Date
    if ($script:WorkerJob -and $script:TestLast) { $g = ($now - $script:TestLast).TotalMilliseconds; if ($g -gt $script:TestGap) { $script:TestGap = $g } }
    $script:TestLast = $now
})
$script:GapTimer.Start()
function Watch-TestBox {
    $ui = $script:UI
    $sfx = if ($env:WU_LOOK -eq 'Dark') { '-dark' } else { '' }
    if ($script:Jobs.ContainsKey('check') -and -not $script:TestSeen.check -and $ui.PanelProgress.Visibility -eq 'Visible') {
        $script:TestSeen.check = $true
        Write-AppLog "TEST box during check: $($ui.PanelProgress.Visibility) moving $($ui.PgBarItem.IsIndeterminate) title '$($ui.PgTitle.Text)'"
        if ($sfx) { $ui.BtnPgHide.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); Write-AppLog "TEST box hidden: $($ui.PanelProgress.Visibility) status '$($ui.TxtStatus.Text)'" }
    }
    $w = $script:WorkerJob
    if ($w -and $w.Action -eq 'install' -and -not $script:TestSeen.install) {
        $st = Read-WorkerStatus $w.Status
        if ($st -and [int]$st.Current -eq 2 -and $st.Phase -eq 'Downloading' -and [int]$st.ItemPercent -ge 30 -and [int]$st.ItemPercent -le 80 -and $ui.PgItemPct.Text) {
            $script:TestSeen.install = $true
            Save-TestShot "progress$sfx" -KeepBox
            Write-AppLog "TEST box during install: step '$($ui.PgStep.Text)' all $($ui.PgAllPanel.Visibility) pct '$($ui.PgItemPct.Text)' mb $($ui.PgPhase.Text -match ' MB of ') stop $($ui.BtnPgStop.Visibility)"
        }
    }
}
$script:TestTimer = New-Object Windows.Threading.DispatcherTimer
$script:TestTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$script:TestTimer.Add_Tick({
    try {
        if (-not $script:Started) { return }
        if (-not (Test-Idle)) { Watch-TestBox; $script:TestWait++; if ($script:TestWait -gt 900) { Write-AppLog 'TEST timed out waiting'; $script:Window.Close() }; return }
        $script:TestWait = 0
        $ui = $script:UI
        $script:TestStep++
        $dark = $env:WU_LOOK -eq 'Dark'
        $sfx = if ($dark) { '-dark' } else { '' }
        if ($script:TestReal) {
            switch ($script:TestStep) {
                1 { if (-not $script:Checked) { Start-Check } }
                2 { Write-AppLog "TEST real: $($script:Updates.Count) offered, $($script:Hidden.Count) hidden, $($script:History.Count) history, error '$script:CheckError'"; Select-Tab 'History' }
                3 { Select-Tab 'Settings' }
                4 { Select-Tab 'Updates'; Write-AppLog 'TEST done'; $script:Window.Close() }
            }
            return
        }
        switch ($script:TestStep) {
            1 { if (-not $script:Checked) { Start-Check } }
            2 { Write-AppLog "TEST updates $($script:Updates.Count) hidden $($script:Hidden.Count) history $($script:History.Count) ticked $(@($script:Updates | Where-Object Ticked).Count)"; Select-Tab 'Updates' }
            3 { Save-TestShot "updates$sfx" }
            4 { $ui.TxtFindU.Text = 'cumulative' }
            5 { Write-AppLog "TEST find shows $($script:ShownU.Count) clear enabled $($ui.BtnClearU.IsEnabled)"; $ui.BtnClearU.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
            6 { Write-AppLog "TEST after clear shows $($script:ShownU.Count) text '$($ui.TxtFindU.Text)'"; Select-Tab 'History' }
            7 { Save-TestShot "history$sfx" }
            8 { Select-Tab 'Hidden' }
            9 { Save-TestShot "hidden$sfx" }
            10 { Select-Tab 'Settings' }
            11 { Save-TestShot "settings$sfx" }
            12 { Select-Tab 'Updates'; foreach ($r in $script:Updates) { $r.Ticked = $r.Kind -eq 'Security' }; Update-Buttons; Write-AppLog "TEST install button '$($ui.TxtInstall.Text)'"; Invoke-Install }
            13 {
                Write-AppLog "TEST after install: $($script:Updates.Count) offered, restart bar $($ui.PanelRestart.Visibility), status '$($ui.TxtStatus.Text)'"
                Write-AppLog "TEST result box: $($ui.PanelProgress.Visibility) '$($ui.PgTitle.Text)' ok $($ui.BtnPgOk.Visibility) longest gap $([int]$script:TestGap) ms"
                Save-TestShot "progress-done$sfx" -KeepBox
                $ui.BtnPgOk.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                Write-AppLog "TEST after OK: $($ui.PanelProgress.Visibility)"
                if ($dark) { $script:TestStep = 99 } else { Save-TestShot 'after-install' }
            }
            14 { $r = @($script:Updates | Where-Object Kind -eq 'Driver')[0]; Invoke-HideRows -Rows @($r) }
            15 { Write-AppLog "TEST after hide: $($script:Updates.Count) offered, $($script:Hidden.Count) hidden"; foreach ($r in $script:Hidden) { $r.Ticked = $true }; Invoke-HideRows -Rows @($script:Hidden | Where-Object Ticked) -Unhide }
            16 { Write-AppLog "TEST after unhide: $($script:Updates.Count) offered, $($script:Hidden.Count) hidden"; [void](Start-WorkerJob -Action 'pause' -Weeks 2 -What 'Pausing.') }
            17 { Write-AppLog "TEST after pause: '$($ui.FactPaused.Text)'"; [void](Start-WorkerJob -Action 'resume' -What 'Resuming.') }
            18 { Write-AppLog "TEST after resume: '$($ui.FactPaused.Text)'"; Invoke-Repair }
            19 { Write-AppLog "TEST after repair: '$($ui.TxtStatus.Text)' box '$($ui.PgTitle.Text)' $($ui.PanelProgress.Visibility)"; Hide-ProgressBox; $h = @($script:History | Where-Object CanUninstall)[0]; Invoke-Uninstall $h }
            20 { Write-AppLog "TEST after uninstall: '$($ui.TxtStatus.Text)'"; $script:TestTimer.Stop(); Show-About -Owner $script:Window; $script:TestTimer.Start() }
            21 { Write-AppLog 'TEST done'; $script:Window.Close() }
            100 { Write-AppLog 'TEST done'; $script:Window.Close() }
        }
    } catch { Write-AppLog "TEST error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"; $script:Window.Close() }
})
# The About box closes itself after a moment.
$script:TestTimer.Start()
$script:AboutCloser = New-Object Windows.Threading.DispatcherTimer
$script:AboutCloser.Interval = [TimeSpan]::FromMilliseconds(700)
$script:AboutCloser.Add_Tick({ foreach ($w in @($script:Window.OwnedWindows)) { if ($w.Title -like 'About*') { $w.Close() } } })
'@ | Set-Content -LiteralPath $hook -Encoding UTF8
# Show-About is modal: close it with a timer that runs inside its own loop.
(Get-Content -LiteralPath $hook -Raw) + "`n`$script:AboutCloser.Start()`n" | Set-Content -LiteralPath $hook -Encoding UTF8

function Invoke-AppRun([string]$Look, [switch]$RealRun) {
    $data = Join-Path $env:TEMP "wu-test-$PID-$Look"
    if (Test-Path -LiteralPath $data) { Remove-Item -LiteralPath $data -Recurse -Force }
    New-Item -ItemType Directory -Path $data | Out-Null
    $env:WU_DATA_DIR = $data; $env:WU_SELFTEST = $hook; $env:WU_LOOK = $Look; $env:WU_AUTO_ANSWER = 'yes'
    $env:WU_TEST_SHOTS = if ($NoShots -or $RealRun) { '' } else { $shots }
    $env:WU_TEST_REAL = if ($RealRun) { '1' } else { '0' }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$app`"")
    if (-not $RealRun) { $argList += '-Demo' }
    $p = Start-Process -FilePath $ps -ArgumentList $argList -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit(600000)) { $p.Kill(); Write-Result $false "$Look run timed out" }
    $log = Join-Path $data 'Windows Updates.log'
    $text = if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Raw } else { '' }
    foreach ($v in 'WU_DATA_DIR', 'WU_SELFTEST', 'WU_LOOK', 'WU_AUTO_ANSWER', 'WU_TEST_SHOTS', 'WU_TEST_REAL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
    return @{ Log = $text; Exit = $p.ExitCode; Data = $data }
}

if ($Real) {
    Write-Output 'Real start (reads Windows Update only)'
    $r = Invoke-AppRun -Look 'Light' -RealRun
    Write-Result ($r.Log -match 'TEST done') 'finished'
    Write-Result ($r.Log -notmatch 'Error:|TEST error') 'no errors in the log'
    Write-Result ($r.Log -notmatch '\[admin\]') 'nothing ran as admin'
    ($r.Log -split "`r?`n" | Where-Object { $_ -match 'TEST real|Check now' }) | ForEach-Object { Write-Output "        $_" }
} else {
    if (-not $NoShots -and -not (Test-Path -LiteralPath $shots)) { New-Item -ItemType Directory -Path $shots | Out-Null }
    Write-Output 'Demo start, light (every pretend action)'
    $r = Invoke-AppRun -Look 'Light'
    $L = $r.Log
    Write-Result ($L -match 'TEST done') 'finished'
    Write-Result ($L -notmatch 'Error:|TEST error') "no errors in the log$(if ($L -match '(Error:.*|TEST error.*)') { ": $($Matches[1])" })"
    Write-Result ($L -match 'TEST updates 6 hidden 1 history 11 ticked 4') 'demo lists filled, optional ones unticked'
    Write-Result ($L -match 'TEST find shows 2 clear enabled True') 'Find filters, Clear is enabled'
    Write-Result ($L -match "TEST after clear shows 6 text ''") 'Clear empties Find'
    Write-Result ($L -match "TEST install button 'Install 2 ticked'") 'Install button counts the ticked'
    Write-Result ($L -match 'Finished: install \(done\)') 'worker: install finished'
    Write-Result ($L -match 'TEST after install: 4 offered, restart bar Visible') 'installed ones gone, restart bar shown'
    Write-Result ($L -match 'TEST after hide: 3 offered, 2 hidden') 'hide moves it to Hidden'
    Write-Result ($L -match 'TEST after unhide: 5 offered, 0 hidden') 'unhide brings them back'
    Write-Result ($L -match "TEST after pause: 'Until ") 'pause shows in the header'
    Write-Result ($L -match "TEST after resume: 'No'") 'resume clears it'
    Write-Result ($L -match 'Finished: repair \(done\)') 'worker: repair finished'
    Write-Result ($L -match 'Finished: uninstall \(done\)') 'worker: uninstall finished'
    Write-Result ($L -notmatch 'Asking for admin.*\r?\n.*Windows asks') 'no admin asked for in the demo'
    Write-Result ($L -match "TEST box during check: Visible moving True title 'Checking for updates'") 'progress box shows during Check now'
    Write-Result ($L -match "TEST box during install: step 'Update 2 of 2' all Visible pct '\d+%' mb True stop Visible") 'progress box: update 2 of 2, its %, MB, overall bar, Stop'
    Write-Result ($L -match "TEST result box: Visible 'Done: 2 installed, restart needed' ok Visible") 'result in the box: Done: 2 installed, restart needed'
    Write-Result ($L -match 'TEST after OK: Collapsed') 'OK closes the box'
    $gap = if ($L -match 'longest gap (\d+) ms') { [int]$Matches[1] } else { 99999 }
    Write-Result ($gap -lt 1000) "window stayed responsive while installing (longest pause $gap ms)"
    Write-Result ($L -match "TEST after repair: .* box 'Done: Windows Update repaired' Visible") 'repair result in the box'
    Write-Result (Test-Path -LiteralPath (Join-Path $shots 'progress.png')) 'screenshot of the box (progress.png)'
    Write-Output 'Demo start, dark (screenshots)'
    $r2 = Invoke-AppRun -Look 'Dark'
    Write-Result ($r2.Log -match 'TEST done') 'finished'
    Write-Result ($r2.Log -notmatch 'Error:|TEST error') 'no errors in the log'
    Write-Result ($r2.Log -match "TEST box hidden: Collapsed status 'Asking Windows Update") 'Hide hides the box; the bottom line carries on'
    Write-Result ($r2.Log -match "TEST box during install: step 'Update 2 of 2'") 'progress box in the dark look'
}
Remove-Item -LiteralPath $hook -Force -ErrorAction SilentlyContinue
Write-Output ''
if ($fail) { Write-Output "$fail failed."; exit 1 } else { Write-Output 'All passed.' }
