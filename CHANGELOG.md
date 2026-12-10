# Changelog

## 1.2.0 - 2026-12-10

- Phone notifications: scan the QR code in Settings > Phone notifications to get job messages on a phone, with no app to install. The page also shows live progress, and every message is encrypted and signed by the Mac. On iPhone, add the page to the Home Screen from Safari. On Android, set Chrome's battery use to Unrestricted so messages arrive while the phone sleeps. Send to Phone is in the menu, and phones can be renamed in Settings.
- Job finished messages give the average speed, with one phone message per card's verifies.
- Mac notifications for DaVinci Resolve renders, with their own switch. Finished renders keep their final state.
- Each running job shows its own speed or FPS in its row, and a slow copy gets an orange "slow" beside its kind.
- The menu bar always names what it measures: Copy, Verify or Upload.
- The mounted volumes list, its ticks and its Settings section are gone.
- The island keeps its top row in place when it opens, and opens evenly on both sides without jumping.

## 1.1.0 - 2026-12-05

- Backup Monitor is now DIT Monitor. Settings, notifications and updates carry over. A copy that updates itself keeps its old file name in Applications; install from the DMG to get "DIT Monitor.app".
- About lists Silverstack XT, Silverstack Lab and DaVinci Resolve.
- The slow copy warning is off by default; switch it on in Settings. A choice already made in Settings is kept.
- The GitHub repository is now Briantoma/DITMonitor.

## 1.0.9 - 2026-12-04

- The menu bar menu no longer has Show Island (it stays in Settings), and Quit no longer shows a cross icon.

## 1.0.8 - 2026-12-04

- DaVinci Resolve renders: jobs in Resolve's render queue, background renders included, are listed with Silverstack's jobs, tagged Resolve, with their FPS and time left. Needs Resolve's Preferences > System > General > External scripting using set to Local. On by default in Settings (Show DaVinci Resolve renders).
- Follow first (Menu bar settings): when Silverstack and Resolve both have a job running, choose whose job the menu bar pill shows.
- Drag Percentage, Speed, Time left and Jobs in Settings to set their order in the menu bar pill; the wheel stays first.
- Running jobs take two lines: names and kind, then a full-width bar with the percentage and time left. Queued and finished jobs stay on one line.
- One-line rows show a verify as card → disk, and queued jobs simply say waiting.
- A job that is quiet while another job is moving is waiting for one of Silverstack's slots, not stuck: no orange, "waiting" in its row, and it no longer drags down the combined speed or time left.
- Settings switches are all aligned on the right edge.

## 1.0.7 - 2026-11-30

- Every job is one line in the island and the menu: name, kind, a thin progress bar, then the percentage and time left, "Failed" in red, or how long it has waited. Up to 20 jobs, then "+N more".
- A failed job turns the menu bar pill red but keeps the running job's figures; "Failed" shows only when nothing else is running.
- Clear Failed Jobs, in the island and the menu, removes failed jobs and their red warning. Clearing past jobs clears failed ones too.
- Parallel jobs show their combined copy and verify speed and the longest time left; an offload's speed comes from its copy phase.
- Copy, Verify and Transcode tags beside card names, Clear for past jobs, foldable Settings sections that size to their content, and the island capped to the screen's height.

## 1.0.6 - 2026-11-18

- Past jobs can be hidden from the island and the menu in Settings, which also chooses how many: today's, this week's, or the last 5, 10 or 20. Finished jobs are now kept between launches for 14 days, so This week survives a restart or an update.
- The island can wait until the pointer has rested on the notch for 0.1, 0.3, 0.5 or 1 second before opening (Settings).
- Show Island in the menu bar menu turns the island on and off.
- Settings has its own Menu bar section, with a preview of the pill drawn as the menu bar draws it.
- The app icon no longer shows blank in the Dock and the app switcher while Settings or About is open.
- The menu scrolls when it is taller than the screen, as on a 1920x1080 display: each job row is its own menu item. Settings also fits the screen's height and scrolls.

## 1.0.5 - 2026-11-10

- Fixes progress, speed and time left freezing or jumping during copies and verifies with newer Silverstack XT 9 versions. Those also write a FileToolService log in the same folder, and while it was the newest file Backup Monitor read it instead of Silverstack's own log. Only Silverstack's own log is followed now, and switching between log files never reads one again from the start.

## 1.0.4 - 2026-11-10

- Verify jobs are named after the disk they check, with the card in the details ("A6MT3_20TB", "Verify D004"). The verify of the card itself shows as "D004 (card)", and a Silverstack Lab job that checks every copy at once shows "Verify on 3 disks".
- Speed and time left are measured by Backup Monitor: the real throughput over the last 20 s, using the last 3 s until 20 s have passed, and nothing for the first 3 s. They change every 5 s, or 1, 2 or 10 s, set in Settings. "—" means nothing moved in the last 20 s. Time left no longer counts the wait before a job starts, which made a 5-minute verify read over an hour.
- Settings chooses what each side of the closed island shows: up to two of the ring, percentage, time left, speed and number of jobs, with a live preview. Without a notch both sides sit next to each other.
- The open island and the menu list up to 8 jobs: the first 3 in full, the others on one line each with a thin progress bar, then "+N more".
- Silverstack Lab: source cards and ingest ticks are read from Lab's own file table.

## 1.0.3 - 2026-11-10

- The island appears with the same timing as the menu bar pill: it fades in, grows out of the notch, then its ring and text fade in; when it goes, the contents fade out and it shrinks back into the notch. Opened by hovering the notch between jobs, it still shows and hides at once.
- If the pill would be hidden by the notch or pushed off a full menu bar, it leaves out the number of jobs, then the wheel, then the percentage, then the speed, for that job.
- With no readouts chosen (or none that fit), the drive icon itself takes the job's colour: orange, red or green.
- Show Demo copies from a sample camera card and shows the slow warning and notification when its speed is under the camera minimum.
- The Island and Menu bar icon switches no longer look greyed out; switching off the last one beeps and keeps it on.
- Updates install themselves: Install and Relaunch in Settings or the menu downloads the new version, checks it is Backup Monitor, newer, signed by Oz Color and accepted by macOS, swaps it in and reopens. Download stays for when the app can't replace itself.
- The menu bar menu shows the same job rows as the island: progress bars, details, current file, queued and recently completed jobs, updating while the menu is open.
- The menu bar readout fits its text, and grows or shrinks over half a second when the text gets longer or shorter, so the icons beside it move gently instead of jumping. A longer text waits until the pill has room for it, so nothing is ever cut off. Each part keeps room for two-digit percentages and seconds and for speeds up to 999.9 MB/s, so the pill changes size far less often. Numbers sit at the right of their room, so "%", "MB/s" and "s" stay in place.
- The readout sits on a pill that fades in as a circle and widens over one second, each part of the text (percentage, speed, time) fading in once it fits whole; at the end the text fades out, then the pill folds back the same way. In step with the display, drawn on whole pixels, and drawn as the button's own image, so menu bar managers like Ice never show their background beside it while it changes size. Neutral while copying, orange when a card is slow or the log goes quiet, red for errors or a failed job (until dismissed), green with "Done" for 2 seconds after the last job succeeds. Drawn by the app, so the text is no longer cut short with "…" while the width changes.

## 1.0.2 - 2026-11-09

- Check for Updates button at the bottom of Settings, with the result of the last check.

## 1.0.1 - 2026-11-09

- Cmd-W closes Settings and About; Cmd-C, Cmd-V, Cmd-X, Cmd-A and Cmd-Z work in the Settings fields (the app now has a main menu while a window is open).

## 1.0 - 2026-11-09

First public release, as Backup Monitor (previously Silverstack Island).

- Slow copy warning per source card on its real speed (file sizes over copy times), with camera letters or full card names and a minimum speed for camera cards, audio cards (CANTAR_SD by default) and other sources.
- Settings window: island and menu bar icon on or off, menu bar readouts, card groups, volumes to hide, notifications, Open at Login, Show Demo, version. The menu keeps only volumes, Settings, About and Quit.
- Menu bar readouts: percentage, speed, time remaining, number of jobs, progress wheel.
- Notifications for slow copies (on by default), jobs finished, failed or stopped, and unreadable logs.
- Warning when Silverstack is running but its log can't be read.
- Mounted volumes checklist in Settings to hide volumes; disk images (DMGs) are no longer listed.
- New app icon: a stack of drives inside a progress ring.
- Universal build for Apple Silicon and Intel Macs.
- Update check against GitHub releases, About window.
