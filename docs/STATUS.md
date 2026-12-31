# Status of the v1.0.0 candidate

There is no stable release yet, because the hands-on checks below still need a person.

## Status

**547 entries: 314 Implemented, 212 Experimental, 20 Blocked, 1 Pending.** [FEATURES.md](../FEATURES.md) names the evidence or the blocker for each one.

- **Implemented**: a named automated test passes.
- **Experimental**: built and tested against simulated devices or fixtures, with a stated limit. In most cases a live check on real hardware, or with a permission only a person can grant, is outstanding.
- Several entries expose one shared capability. The totals count entries, not separate pieces of engineering.

| Category | Implemented | Experimental | Blocked | Pending | Total |
|---|---:|---:|---:|---:|---:|
| 01 Command Center | 19 | 6 | 0 | 0 | 25 |
| 02 System monitor | 19 | 10 | 1 | 0 | 30 |
| 03 Performance optimization | 14 | 8 | 0 | 0 | 22 |
| 04 Window management | 0 | 21 | 0 | 0 | 21 |
| 05 Display management | 2 | 13 | 3 | 0 | 18 |
| 06 Keyboard and peripherals | 1 | 18 | 7 | 0 | 26 |
| 07 Clipboard manager | 16 | 3 | 0 | 0 | 19 |
| 08 Storage and files | 37 | 6 | 0 | 0 | 43 |
| 09 Application manager | 12 | 5 | 2 | 0 | 19 |
| 10 Archive manager | 11 | 3 | 0 | 0 | 14 |
| 11 Automation engine | 16 | 7 | 0 | 0 | 23 |
| 12 Developer toolkit | 37 | 6 | 2 | 0 | 45 |
| 13 Local AI | 7 | 12 | 1 | 0 | 20 |
| 14 Network and transfer | 13 | 6 | 0 | 0 | 19 |
| 15 Audio | 3 | 13 | 0 | 0 | 16 |
| 16 Media toolkit | 22 | 2 | 0 | 0 | 24 |
| 17 Screenshots and recording | 8 | 13 | 0 | 0 | 21 |
| 18 Desktop customization | 2 | 18 | 1 | 0 | 21 |
| 19 Productivity | 14 | 5 | 1 | 0 | 20 |
| 20 Privacy and security | 14 | 3 | 1 | 0 | 18 |
| 21 Gaming center | 9 | 12 | 0 | 0 | 21 |
| 22 Battery and power | 10 | 7 | 1 | 0 | 18 |
| 23 Interface and settings | 24 | 7 | 0 | 1 | 32 |
| 24 Operating modes | 4 | 8 | 0 | 0 | 12 |

## Blocked

| Entries | Dependency |
|---|---|
| 06.01 to 06.07 Razer keyboard lighting | Razer publishes no interface. Undocumented device writes are out of bounds. |
| 05.01, 05.02 display backlight and DDC | Needs private frameworks on Apple silicon. Software dimming is offered and labelled as such. |
| 05.06 rotation, 22.10 charge limit, 18.14 arranging other apps' menu bar items | macOS has no public interface. |
| 02.09 fan speed | The reading needs private access. |
| 09.04, 09.05 Homebrew, 12.34 simulators, 12.36 Codex, 13.02 MLX | Not installed on the test Mac, so not checked. |
| 19.17 website blocking | Needs a Safari extension or a signed network filter. |
| 20.10 private browser windows | Browsers give other apps no reliable signal. |

23.30, the extension marketplace, is Pending: it is planned for later. Local extensions work.

## Performance

MacBook Air M4, 16 GB, macOS 26, on power, one external display. Release build, default tools on, three five-minute runs side by side on a busy Mac. Measured shortly before the latest terminal fix.

| Budget | Goal | Result |
|---|---|---|
| Idle CPU, 5 min, window closed | below 0.5% | **0.003%** |
| Idle memory, steady | below 80 MB | **18 MB** |
| Idle memory, peak | recorded | 19 MB |
| Launch to window, 5 starts | under 1 s | **597 to 606 ms**, warm disk cache |
| Palette, 30 openings | p95 under 100 ms | **p95 13.7 ms**, median 3.9, slowest 34.2 |
| Idle connections, 5 min | none | **none**, sampled every 5 seconds |

**The screen was locked during these runs.** macOS may skip some drawing then, so the launch, palette and open-window numbers need one repeat with the screen unlocked: `scripts/measure.py 5 launch`, `scripts/measure.py 5 palette` and `scripts/measure.py 60 window`. The script records the lock state. Earlier builds gave idle CPU of 0.033%, launches of 599 to 650 ms and a palette p95 of 22.8 and 30.5 ms.

Two more limits. A true cold start needs a restart, so it was not measured. Palette time runs from the shortcut handler to a drawn, focused field and leaves out the time macOS takes to deliver the key press.

### Added cost

| Setup | CPU | Memory | Peak |
|---|---:|---:|---:|
| Default, window closed, 5 min | 0.003% | 18 MB | 19 MB |
| Menu bar readings and background history, 5 min | 0.228% | 19 MB | 19 MB |
| Automation triggers on, no workflows, 5 min | 0.003% | 18 MB | 19 MB |
| Overview open, 1 min | 1.058% | 96 MB | 100 MB |
| Live wallpaper paused behind other windows, 1 min | 0.016% | 29 MB | 78 MB |
| Live artwork drawing at full size, 20 frames a second, 1 min | 3.878% | 90 MB | 90 MB |

The artwork figure is the app's own processor time. Graphics and window server cost are not included. Nothing was measured during a game or a model run.

## Checks

| Check | Result |
|---|---|
| Automated tests | 439 pass. |
| Release build from a clean checkout | passes, ad-hoc signature verified |
| Launch, run and quit with no network, no Ollama, no external drive, and all three together | pass. A sandbox hid each one from the app. Nothing was disconnected. |
| Launch and quit with no permissions granted | passes |
| Renamed drive | passes with a made-up Steam library: found, previewed, repaired on request, restorable |
| No second display | Losing a display is simulated. |
| Reversible Gaming session | passes with simulated settings, including a manual change made during the mode |
| One real, low-risk action | a real sleep assertion is taken and released |
| Verified move | passes between an internal and an external drive, with temporary files |
| Interface | every page and tab rendered in tests. By eye: every page in Noir, several in Ivory, the overview in all four themes, wide and narrow. |

## Review

A separate read-only review of the code reported 15 problems. All were fixed, and each has a regression test except the GIF limit, which needs a real recording. The serious ones:

- An imported settings file could switch on a stranger's workflow with its approvals.
- A "verified" move could skip unreadable or protected files, then offer the original for the Trash.
- Uninstalling one app could include another app's data when their identifiers began the same way.
- Reading the window layout during a mode could overwrite the arrangement it was meant to restore.

A later check found about 20 commands labelled "Reads only" that did change something, including "Run workflow". They now say what they do, and a test guards the labels.

## Not yet proven on real hardware

- Moving other apps' windows, typing into them, and remapping keys and buttons: needs Accessibility.
- Screenshots, recording, microphone, camera and per-app sound: needs each permission.
- Display modes, software dimming, Dock, wallpaper and audio switching: tested on simulated devices only.
- Loading, unloading and running a real model.
- Game controllers, a second display, a second Mac, unplugging a device, and battery events.
- A full VoiceOver pass by a person. File transfer encryption has had no outside review.

## Known issues

- The app is ad-hoc signed on the Mac that builds it. After a rebuild, macOS may ask for permissions again.
- MKV, WebM and AVI are refused, and there is no MP3 export. macOS has no built-in support.
- The terminal does not reflow old lines on resize or pass mouse input to programs.
- The calendar widget shows dates, not events. Encrypted RAR archives are not supported.

## Recovery

Settings a mode changed are recorded before the change and stay listed under Modes until restored, also after a crash. File actions go to the Trash. Deleted notes and tasks can be restored for 30 days. To start over, quit and move `~/Library/Application Support/Workstation` to the Trash.
