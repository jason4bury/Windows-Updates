<p align="center">
  <img src="assets/Windows-Updates.png" alt="Windows Updates icon" width="128">
</p>

# Windows Updates

Check, install, hide and undo Windows updates, and see what went wrong, in plain words.

![Version](https://img.shields.io/badge/version-v1.01-blue) ![Platform](https://img.shields.io/badge/platform-Windows-0078D6) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE) ![Licence](https://img.shields.io/badge/licence-MIT-green) ![Last commit](https://img.shields.io/github/last-commit/jason4bury/Windows-Updates)

## ✨ Features

Windows Updates is a PowerShell/WPF tool for Windows Update itself: security and quality updates, .NET, drivers and Defender. It uses the same Windows Update Agent that Settings does, and shows more at once. (Apps from winget are [Winget Update Manager](https://github.com/jason4bury/Winget-Update-Manager)'s job.)

- **The header says where you stand**: your Windows edition, version and build (such as Windows 11 Pro, 25H2, build 26100.4652), when Windows Update last checked and last installed something, whether a restart is pending and whether updates are paused.
- **Check now** asks Windows Update what it has for this PC, in the background, so the window never freezes. Each update shows its title, KB number (a link to Microsoft's page about it), kind, classification, importance (Important, Recommended or Optional) and size. Hover over one for everything, with Microsoft's description.
- **The colours of the Windows flag** say what kind each update is: a stripe and a label in red for security updates, green for virus definitions, yellow for drivers and optional updates, blue for the rest.
- **Tick and install**: everything starts ticked except optional updates and optional drivers. **Install** downloads and installs them one at a time and says how each went. **Stop after this one** stops cleanly between updates.
- **A progress box** in the middle of the window while anything is going (and the line at the bottom too): "Update 2 of 3", the update's name, a bar for that update with MB downloaded, and a bar for all of them. Check now, Hide, Pause, Uninstall and Repair show it too. When it's done, the box says how it went ("Done: 2 installed, restart needed") until you click OK, or goes by itself when all went well. **Hide** puts it away; the job carries on.
- **A restart bar** when Windows needs one, with **Restart now** (asks first) and **Later**.
- **Hide** an update so Windows stops offering it; the **Hidden** tab lists hidden ones and unhides them.
- **History**: everything Windows Update has installed or tried to, newest first. Failed ones say why in plain words (such as "often the small System Reserved partition is full, or a VPN was connected"), with Windows' error code. Leave out the daily virus definition updates, show failed or succeeded only, and Find with Clear.
- **Uninstall** an update by its KB number with Windows' own update remover (`wusa`), after asking.
- **Pause updates** for 1 to 5 weeks, the same pause as Settings > Windows Update, and **Resume**.
- **Repair Windows Update** when it's stuck: stops the services, renames `SoftwareDistribution` and `catroot2` with the date on their names (nothing is deleted) and starts them again. Asks first and says exactly what it will do.
- **Needs no admin to look**: checking and history run as you. Only the actions that change Windows ask for admin, each time (see [Admin](#admin-how-it-works)).
- **Light or dark**: Light, Dark or the same as Windows. Remembers its size and place.

## 🖼️ Screenshots

![Windows Updates: the Updates tab](docs/screenshots/updates.png)

![The progress box while installing](docs/screenshots/progress.png)

![The result in the box, with each update's result](docs/screenshots/progress-done.png)

![The History tab, dark](docs/screenshots/history-dark.png)

![The Settings tab](docs/screenshots/settings.png)

The screenshots use `-Demo`'s made-up updates.

## 📋 Requirements

- Windows 10 or 11.
- Windows PowerShell 5.1 (built into Windows) with .NET Framework 4.7.2 or later.
- An admin account (or its password) for installing, hiding, pausing, uninstalling and repairing. Looking needs none.

## 📦 Installation

1. Download `Windows-Updates-v1.01.zip` from the [latest release](../../releases/latest) and unzip it wherever you like to keep it.
2. Double-click **Windows Updates.cmd** in the unzipped folder. It makes a **Windows Updates** shortcut there and in the Start menu, and starts the tool. From then on, use the shortcut, the Start menu or a pinned taskbar button.

Nothing is installed and no Windows settings are changed. The shortcut runs the script with PowerShell's execution policy bypassed for that run only.

**From the repo:** clone it and double-click **Start Windows Updates.cmd**.

### Why no exe

Home tools used to ship as PS2EXE exes, and antivirus programs (ESET among them) kept flagging those exes as generic trojans by mistake. A plain script and a shortcut give the same one-click start without the false alarms, and you can read exactly what runs.

### Build a release

Double-click **Build.cmd** in the repo folder. It reads `build.json`, checks every script for syntax errors and that `$script:AppVersion` matches the newest `CHANGELOG.md` entry, runs PSScriptAnalyzer if it's installed, copies the release files into `..\Builds\Windows Updates v<version>\`, zips that folder for the GitHub release, refreshes `..\Builds\Windows Updates.lnk` (what the Home Launcher starts) and scans the result with ESET's command-line scanner if it's installed.

`tools\Make-Icon.ps1` draws the icon. `tools\Test-Start.ps1` starts the app with `-Demo` (light and dark), goes through every tab and every pretend action and saves the screenshots; `-Real` starts the real app, checks and reads the history, and changes nothing.

## 🚀 Usage

1. Start Windows Updates (the shortcut, the Start menu, or **Windows Updates.cmd**). It checks for updates as it opens.
2. On **Updates**, untick anything you don't want, then click **Install N ticked**. Windows asks for admin once; the bottom bar shows each update downloading and installing.
3. If a restart is needed, the yellow bar says so: **Restart now** or **Later**.
4. **History** shows how every update went. A failed one says why; hover over it for the code and more.
5. Something you never want? **Hide** it. Updates causing trouble? **Uninstall** on its History row, or **Pause** on Settings.

Press **F1** for Help (a page per tab), **F5** to check, **Ctrl+1** to **Ctrl+4** for the tabs and **Ctrl+F** to find.

### Admin: how it works

The window always runs as you, never as admin. Checking, reading the history, the restart state and the pause state all work without admin.

Installing, hiding, unhiding, pausing, resuming, uninstalling and Repair need admin. For each one, the window writes a small job file in its data folder and starts a second, hidden copy of `Windows-Updates.ps1` with `-Worker <job file>`, elevated, so Windows asks the usual UAC question. That copy does that one job (it re-reads the updates by their IDs from Windows Update, so it acts only on what you ticked), writes its progress to a status file the window shows, logs what it did, and exits. Say **No** to UAC and nothing is changed.

Why this way: the window can't be frozen by a long install, it never holds admin rights while you browse, and every change is one you clicked, with Windows' own question in front of it.

### Try it without touching Windows Update

`powershell -File Windows-Updates.ps1 -Demo` shows made-up updates and history. Install, Hide, Pause, Repair and Uninstall go through the same worker, but pretend: nothing real is changed and no admin is asked for.

## ⚙️ Configuration

The **Settings** tab has Pause (1 to 5 weeks) and Resume, Repair Windows Update, Open Windows Update in Settings, the look (Light, Dark or the same as Windows, from the next start) and **Check for updates when Windows Updates opens**. Save keeps you on the tab. History remembers **Leave out virus definition updates**.

**Pausing** writes the same values Settings > Windows Update > Pause updates does (`PauseUpdatesStartTime`, `PauseUpdatesExpiryTime` and the feature and quality ones, under `HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings`); **Resume** removes them.

**Repair** renames `C:\Windows\SoftwareDistribution` and `C:\Windows\System32\catroot2` to `...old-<date>-<time>`. To undo it, stop the Windows Update, BITS and Cryptographic Services services, delete the new folders Windows made and rename the `.old-` ones back. Once updates install normally again, the `.old-` folders can simply be deleted.

**Installing** accepts an update's licence terms where it has them, as Settings > Windows Update does.

**Where settings live:** everything Windows Updates stores is in `%APPDATA%\Windows Updates\`: `settings.json`, `Windows Updates.log` (what was installed, hidden, paused, uninstalled or repaired, and any errors; the admin part writes to it too) and `jobs\` (the admin part's job and status files, removed when it's done). It stays on your PC and is never inside the repo or the `Builds\` folder, so rebuilding or updating can't touch it.

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📄 Licence

[MIT](LICENSE). Copyright (c) 2026 Jason Rhodes.

Created by Jason Rhodes, built with Claude (Anthropic).
