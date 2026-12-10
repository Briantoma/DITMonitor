# DIT Monitor

**[Download DIT Monitor (DMG)](https://github.com/Briantoma/DITMonitor/releases/latest)** · [all releases](https://github.com/Briantoma/DITMonitor/releases)

Follows Silverstack offloads, verifies and transcodes, and DaVinci Resolve renders, around the notch and in the menu bar, and warns when a card copies too slowly. For Silverstack XT, Silverstack Lab and DaVinci Resolve. Not affiliated with Pomfort or Blackmagic Design. Original idea from Joe Jamieson.

Open the DMG and drag DIT Monitor to Applications. Apple Silicon and Intel, macOS 13 or later. Signed by Oz Color and notarized by Apple, so it opens like any downloaded app. At first launch, allow notifications.

## Island

<p align="center">
  <img src="docs/island-closed.png" width="500" alt="Closed island: progress ring and speed left of the notch, percentage and time left on the right">
</p>
<p align="center">
  <img src="docs/island.png" width="460" alt="Open island: two offloads and a verify running, a verify and a transcode waiting">
</p>

On a Mac with a notch, the island grows out of the notch while a job runs and stays hidden otherwise. Without a notch it sits at the top centre of the screen, with no gap in the middle. Each side shows up to two of: progress ring, percentage, time left, speed, number of jobs (chosen in Settings, with a preview).

Hover it to open the job list. A running job takes two lines: card and kind (Copy, Verify, Transcode, Resolve), then a bar with its percentage and time left. Waiting and finished jobs take one line; a verify reads `CARD → DISK`. Up to 20 jobs, then "+N more". Below: recently completed jobs (today, this week, the last 5, 10 or 20, or none), Settings and Quit. The island can wait until the pointer rests on it for 0.1 to 1 second before opening.

Colours: orange when a card copies too slowly or a job stops moving, red for a failed job until Clear Failed Jobs, green when it is done.

## Menu bar

<p align="center"><img src="docs/menubar-copy.png" width="460" alt="Menu bar pill: progress wheel, 39%, Copy 651.9 MB/s, Verify 423.4 MB/s, 13s left"></p>
<p align="center"><img src="docs/menubar-render.png" width="238" alt="Menu bar pill during a render: progress wheel, 45%, 1318 FPS, 12s left"></p>

While a job runs the icon becomes a pill with the progress wheel and any of percentage, speed, time left and number of jobs, dragged into the order you want in Settings. It opens from a circle when a job starts and folds back when it ends: neutral while copying, orange when a card is slow or a job stops moving, red when a job fails (it keeps showing the running job's figures), green with "Done" for 2 seconds after the last job succeeds. If the notch or a full menu bar would hide it, it drops the number of jobs, then the wheel, the percentage and the speed.

The menu lists the same jobs as the island, then Clear Failed Jobs when there are any, Phone notifications, Settings, About and Quit.

## Speed and time left

Measured by DIT Monitor itself, not taken from Silverstack's log (which overstates real throughput): the real throughput over the last 20 s, the last 3 s until 20 s have passed, nothing for the first 3 s, and "—" when nothing moved for 20 s. An offload shows its copy speed, so the verify after each file doesn't make it swing. Figures refresh every 5 s (1, 2, 5 or 10 in Settings).

Several jobs at once: the menu bar and closed island show a combined speed (Total, Average, Slowest, Fastest or First job) and the longest time left. A job waiting for one of Silverstack's slots, as verifies often do, says "waiting" and is left out of both instead of turning orange. Renders show frames per second.

## DaVinci Resolve

Jobs in Resolve's render queue, background renders included, are listed with Silverstack's jobs, tagged Resolve, with their FPS and time left. In Resolve, set Preferences > System > General > External scripting using to Local. When both apps have a job running, Follow first (Menu bar settings) picks whose job the pill shows. Switch it off in Settings with Show DaVinci Resolve renders.

## Slow copy warning

Each card is checked on its own real copy speed: the size of each file over the time its copy phase took. After 30 seconds of copying under the minimum for its group, the job turns orange, the pill turns orange and a notification is sent. Copy phase only. Off by default: switch it on in Settings.

A card's group comes from the entries in Settings, separated by commas: a single letter is a camera letter, the first letter of names like `A015CAZH` or `D902_261103`; anything longer matches the start of a card name, so `CANTAR_SD` also covers `CANTAR_SD_2`. Defaults, all editable:

| Group | Entries | Minimum |
| --- | --- | --- |
| Camera cards | A, B, C, D, E, F, G, H | 500 MB/s |
| Audio cards | CANTAR_SD | 40 MB/s |
| Other sources | everything else, such as `SSD_01` or `DJI` | 150 MB/s |

## Phone notifications

<p align="center">
  <img src="docs/phone-settings.png" width="410" alt="Settings, Phone notifications: two phones added, QR code to add another, live progress switched on">
  <img src="docs/phone-page.png" width="300" alt="Phone page: live progress of a copy, a verify and a Resolve render, a card waiting, and the jobs done today">
</p>

Job messages on a phone, iPhone or Android, with no account and no app to install. In Settings > Phone notifications, click Add a Phone and scan the QR code with the phone's camera. On iPhone, add the page to the Home Screen and open it from there (iOS 16.4 or later). Tap Turn On Notifications and the phone appears in Settings by itself; without internet, Manual pairing gives a code to paste on the Mac.

Choose which messages go out: all jobs done, a job fails or stops, slow copy, a job stuck for 2 minutes, each job finished, Resolve render done or failed. Finished messages give the average speed. Only when I'm away from the Mac sends nothing while the keyboard or mouse was used in the last 5 minutes. Each phone can be renamed, sent a test or removed.

Live progress on the phone page shows the jobs as the island does, every minute while they run and within seconds when one starts, ends or fails. Messages go from the Mac straight to the phone's push service; adding a phone and live progress go through DIT Monitor's relay, encrypted so only your Mac and your phones can read them.

## Settings

<p align="center">
  <img src="docs/settings.png" width="360" alt="Settings: general switches, Menu bar with pill preview, Island with notch preview, Slow copy warning">
  <img src="docs/about.png" width="260" alt="About DIT Monitor">
</p>

General switches (Open at Login, refresh interval, combined speed, past jobs, Resolve, notifications), then Menu bar, Island, Slow copy warning and Phone notifications, each folding shut and each with a live preview where it helps. The island and the menu bar icon can each be switched off; one always stays on. Settings opens on first launch, and whenever the app is opened again from Finder, which is the way back when the icon is hidden. Show Demo runs sample jobs to try it all without Silverstack.

The app checks for a new release once a day. Install and Relaunch, in Settings or the menu, downloads it, checks that it is DIT Monitor, newer, signed by Oz Color and accepted by macOS, replaces the app and reopens it. Nothing is touched if any check fails.

## How it reads Silverstack and Resolve

Read-only. It follows Silverstack's own log in `~/Library/Logs/Silverstack */` and reads each job's size, source and destination volumes from the project database. For Resolve it asks Resolve's own scripting tool for the render queue every 2 seconds while Resolve is open. It never writes to either app and never tells them to do anything.

These are undocumented internals, so an update to Silverstack or Resolve could change them. When Silverstack is running but its log can't be read, the island and the menu say so. Always trust Silverstack's own job status for sign-off.

## Build

```bash
./build.sh
```

Needs only the Command Line Tools. Runs the tests, then builds a universal `build/DIT Monitor.app`. `./build.sh install` also copies it to Applications and opens it; `./build.sh dmg` makes the signed and notarized DMG for a release.
