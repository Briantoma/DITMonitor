# DIT Monitor

Named Backup Monitor until 1.0.9. Bundle ID (`fr.oz-color.backupmonitor`), executable (`BackupMonitor`), and status item autosave name keep the old name on purpose: changing the bundle ID would lose settings and break self-update. The GitHub repo was renamed DITMonitor in 1.1.0; copies before that ask the old API address, which GitHub redirects, so never create a new repo named BackupMonitor. The release DMG is `DITMonitor.dmg` (the updater takes any .dmg asset).

macOS menu bar and notch app that follows Pomfort Silverstack XT / Lab offloads, verifies and transcodes by reading Silverstack's log and project database (read-only). Swift + AppKit/SwiftUI, no Xcode project: `build.sh` compiles with `swiftc`. Published as GitHub releases on Briantoma/DITMonitor; the app updates itself from the latest release.

## Build, test, release

- `zsh ./build.sh`: runs the tests (`tests/main.swift`, compiled with `Sources/Core.swift` and `Sources/Log.swift`), then builds `build/DIT Monitor.app` as a universal binary (arm64 + x86_64, macOS 13+), signed.
- `zsh ./build.sh install`: also copies to /Applications and opens it.
- `zsh ./build.sh dmg`: also builds `build/DITMonitor.dmg`, notarised and stapled. It needs the **Developer ID Application: Oz Color Shop (8HMFSMY38P)** certificate in the keychain and a notarytool keychain profile named **oz-color-notary**. Both were set up on the MacBook only; on another Mac, check `security find-identity -v -p codesigning` and `xcrun notarytool history --keychain-profile oz-color-notary` before releasing.
- Release: raise `CFBundleShortVersionString` and `CFBundleVersion` in Info.plist, add a CHANGELOG entry (newest first), build the DMG, then `gh release create vX.Y.Z build/DITMonitor.dmg --repo Briantoma/DITMonitor --title "DIT Monitor X.Y.Z" --notes-file <notes> --target main`. Notes = that version's CHANGELOG section plus an install line. Check `gh api repos/Briantoma/DITMonitor/releases/latest` returns the new tag. Only release when Thomas says so.
- Thomas sometimes edits README.md on GitHub: fetch and rebase (`--autostash`) before pushing. Don't commit the local `.gitignore` change or `.ignore`.

## Testing without Silverstack running

- `MONITOR_LOG_ROOT` and `MONITOR_DATA_ROOT` point the app at other log and database folders.
- To screenshot the island or Settings: copy `Sources/` to a scratch folder, add a probe in `applicationDidFinishLaunching` that runs `store.runDemo()`, sets `store.isHovering`, opens Settings and captures windows with `screencapture -x -o -l <windowNumber>`, build it as a separate bundle ID (e.g. `fr.oz-color.backupmonitor.probe`) so its preferences don't touch the real app.
- Replay a real log: compile `Sources/Core.swift Sources/Database.swift` with a small main that feeds lines to `Tracker`, looks up `ProjectDatabase.info`, and samples `Pace` every 0.5 s of log time. When replaying old logs, zero `alreadyDoneBytes/Tasks`, as the database by then marks every task finished.

## Decisions to keep

- Logs: follow only Silverstack's own log (`com.pomfort.SilverstackXT9 …`, `…Lab8 …`). Newer XT 9 also writes `com.pomfort.SilverstackFileToolService …` in the same folder; following it froze progress (fixed in 1.0.5). Each file keeps its own read position.
- XT 9 runs one verify job per destination disk plus one for the card; they are titled by the disk (from the verify-resource link table, whose name `Z_<n>VERIFYRESOURCES` differs between versions; Lab 8 keeps files in ZFILERESOURCE, XT 9 in ZVIDEORESOURCE).
- Speed and time left are measured by the app (`Pace`): real throughput over the last 20 s, the last 3 s until 20 s have passed, nothing for the first 3 s, "—" when nothing moved for 20 s. Shown values refresh every 5 s (1/2/5/10 in Settings). Silverstack's own logged speed overstates real throughput.
- Several jobs at once: the menu bar and closed island show a combined speed, chosen in Settings (Total by default, Average, Slowest, Fastest, First job). Copies and verifies are combined apart (uploads count as copies); the menu bar shows "Copy … · Verify …" when both run, the closed island only the followed job's kind (no room). Renders keep their FPS. Island rows keep each job's own speed.
- Rows show the job kind (Copy, Verify, Transcode, Upload) beside the card name; the detail line then starts with the card a verify reads back, or an offload's phase only when it differs from its kind.
- The open menu is rebuilt whenever its rows change (a job finishing, starting or moving to past jobs): a hosted job row keeps its height after its job goes, which left a blank space. Removing or adding items in an open menu does resize it (checked on macOS 27).
- Settings: Menu bar, Island, Slow copy warning and Volumes fold shut (shut by default, remembered). The window measures a hidden full-height copy of the form and fits it, up to the screen; its top edge stays put. Volumes holds "Show in the island and the menu" (`showVolumes`) and then the volumes to hide. Likewise Menu bar and Island each start with their own show switch (one of the two always stays on), and their folded rows say "Off" when off.
- Time left in the menu bar and closed island is the longest of all running jobs; rows keep their own.
- Quiet jobs (`Quiet`): a running job with no log line for 20 s is only stuck (orange, "No update for…", "—") when no other job is moving. Otherwise it is waiting for one of Silverstack's slots, as verifies do: no orange, "waiting" in its row, and it is left out of the combined speed and the longest time left.
- DaVinci Resolve renders (`ResolveQueue`, `ResolveReader`, switch `followResolve`, on by default): every 2 s while Resolve is open, its own `Contents/Libraries/Fusion/fuscript` runs a read-only Lua script (`ResolveRender.script`) listing the current project's render queue. Needs Resolve's External scripting set to Local. Rows are titled by the first output clip ("C007C001_261204VB + more"), tagged "Resolve". Rendering = running; "Ready for background render" = queued; a plain "Ready" job only counts as queued while Resolve is rendering. Renders already Complete when first seen are history and left out; one seen finishing goes to past jobs (start time from Resolve's render time). Time left is Resolve's own; FPS = frames left (from its whole-number percentage) over that time, averaged over 20 s. Renders (Resolve and Silverstack transcodes) show their FPS in the row; the pill shows it when the followed job is a render. Menu bar section: "Follow first" (`menuBarFirst`, Silverstack by default) puts Resolve jobs first for the pill only; the island keeps Silverstack first.
- Menu bar figures: Percentage, Speed, Time left and Jobs are dragged into any order in Settings (`menuBarOrder`, "percent,speed,remaining,jobs"; `FigureDrop` moves them live while dragging). The wheel is the pill's left end, so it stays first. A drag couldn't be tested from a script (no permission to post mouse events on the Mac Studio): only the stored order was checked on screen.
- Settings switches all sit on the right edge at the form's size: rows holding more than a title (Show past jobs, Show DaVinci Resolve renders, fold rows) use `RowSwitch` after their other controls, and info buttons sit beside the title.
- Job rows: a running job takes two lines (names and kind, then a full-width bar with percentage and time left, 42 pt); queued and finished jobs stay on one line (26 pt). The menu is rebuilt when a job switches between the two.
- One-line rows: a verify shows "CARD → DISK" (each truncated in the middle), queued jobs just "waiting", without a timer.
- Slow-copy warning has its own switch in its Settings title (key `notifySlow`): off means no notification and no orange for speed anywhere. Off by default since 1.1.0. A job copying under its minimum gets an orange "slow" after its kind tag in the menu and island rows. Job and log notifications sit in Show; there is no Notifications section.
- Past jobs: Clear in "Recently completed" (menu and island) empties them; jobs that ended before `pastJobs.cleared` stay out.
- An offload's shown speed is its copy speed (`Job.copySpeed`): bytes of files copied in the last minute over the time spent copying them, so the verify after each file no longer makes it swing. Until a file has finished copying, and for every other kind, it is `Pace`'s throughput; a stall still shows "—". Time left stays on `Pace`.
- The open island is capped at the screen height less 40 pt; past jobs and volumes scroll inside it when it would be taller.
- Show Demo runs two offloads and a verify side by side, plus a queued verify and transcode.
- Slow-copy warning: copy phase only, real throughput per card group (camera letters A–H 500 MB/s, audio CANTAR_SD 40 MB/s, others 150 MB/s).
- Island: up to two items per side of the notch, chosen in Settings with a preview; without a notch both sides sit together. Open list: 3 full job rows, then one-line rows up to 8, then "+N more". Optional hover delay (0.1–1 s).
- Menu bar pill: drawn as the status item's own image (menu bar managers like Ice show a grey box otherwise; a faint one remains on macOS 26, accepted). Each job row in the menu is its own menu item so long menus scroll.
- Past jobs: saved 14 days in UserDefaults (`pastJobs.saved`), shown in the island and menu as Today / This week / Last 5, 10, 20, or hidden.
- Self-update: downloads the release DMG, checks bundle ID, newer version, Oz Color team signature and Gatekeeper, swaps the app and relaunches.
- About: Oz Color logo and link, "Original idea from Joe Jamieson", for Silverstack XT, Silverstack Lab and DaVinci Resolve, not affiliated with Pomfort or Blackmagic Design.

## Open

- On Thomas's other Mac (XT 9, five parallel verifies), the island showed 15% / 1m 41s while Silverstack's verifies were nearly done. Likely the log bug fixed in 1.0.5; not confirmed. If it recurs on 1.0.6, get Silverstack's own log from that Mac (not the FileToolService one) and replay it.
- Checked on a 1920x1200 no-notch display (Mac Studio): the no-notch island, one-line rows, Settings. Still not seen: the menu bar menu itself (a probe can't open it while another app is in front) and the Dock icon fix.
- The copy-speed change has only been tested with recorded figures, not a real offload: check it against Silverstack's own figures on the next one.
