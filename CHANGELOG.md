# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.01] - 2027-01-02

### Added
- A progress box in the middle of the window while something is going, as well as the line at the bottom. It's in the flag's colours and follows Light or Dark.
  - Installing: "Update 2 of 3", the update's name, whether it's downloading or installing, a percentage bar for that update (with MB done of the total while it downloads), and a bar for all of them. Stop after this one is on the box.
  - Check now, Hide, Unhide, Pause, Resume, Uninstall and Repair show it too, with a moving bar where Windows gives no percentage, and how long it's taken.
  - When it finishes, the box shows the result ("Done: 2 installed, restart needed", with each update's result, or why one failed). It closes with OK or Esc, and by itself after a few seconds when all went well. Hide puts the box away while the job carries on.

### Changed
- Installs use Windows Update's own progress (it reports each update's percentage and bytes), so the bars move during a download or install rather than jumping at the end. If that can't start, it installs as before, with a moving bar.
- Results from Install, Uninstall and Repair are shown in the box instead of a separate message window.

## [1.00] - 2026-12-30
First release.

### Added
- Header with the Windows edition, version and build, when Windows Update last checked and last installed, whether a restart is pending and whether updates are paused.
- Updates tab: Check now (Windows Update Agent, in the background), with title, KB link, kind, classification, importance and size; tick boxes (optional updates and drivers start unticked), Tick all and Untick all, Find with Clear, and Install with per-update progress and Stop after this one.
- Restart bar with Restart now (asks first) and Later.
- Hide and Unhide (Hidden tab).
- History tab: every install and uninstall with the result and, for failures, why in plain words and Windows' error code; Leave out virus definition updates, Show, Find with Clear, and Uninstall (wusa, asks first).
- Settings tab: Pause 1 to 5 weeks and Resume, Repair Windows Update (asks first; renames, never deletes), Open Windows Update in Settings, the look and Check when it opens.
- Installing, hiding, pausing, uninstalling and Repair run in a separate elevated copy of the script, one job each; the window never runs as admin.
- The four colours of the Windows flag: a stripe under the header, the tab underlines and each row's kind. Four-colour flag icon.
- `-Demo` with made-up updates; Help (a page per tab), About box, Light, Dark or the same as Windows, and the window's size and place remembered.
