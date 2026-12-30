# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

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
