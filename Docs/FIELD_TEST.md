# Field test: Mac, iPhone, Windows in real situations

Written 14 Dec 2026. One sheet for the open device items in `PROGRESS.md` (bold "not yet verified") and `TESTING.md` §5, ordered so each session builds on the last. Tick, note the time, and pull logs after every session.

## Before the first session

| Step | Command or action | Who |
|---|---|---|
| Gate | `Tools/ci.sh` passes | Mac session |
| Mac build | `Tools/package-mac.sh`, install the `.dmg`, quit any older copy | Owner |
| iPhone build | `FLICKIT_ALLOW_ONLINE=1 Tools/refresh-iphone.sh <UDID>` (online: signs with Apple) | Owner's yes, then either |
| Windows build | PC session runs `Docs/PC_BRIEF.md` on `work/windows-w4` (W4: stays running, diagnostics) | PC session |
| Clean slate | Forget "E2E CLI" and Simulator devices on the Mac; keep the iPhone pairing | Owner |

Logs after each session: `Tools/pull-logs.sh <UDID>` (iPhone, Share Extension, Mac into `build/diag`), and `%LOCALAPPDATA%\Flickit\flickit.log` from the PC. Note the clock time of anything odd; the logs are matched by time.

## Session A: at the desk (30 min, Mac + iPhone)

| # | Test | Pass |
|---|---|---|
| A1 | App icons: iPhone home screen, Mac menu bar/Finder, share sheet row | Flick-it icon everywhere, no blank or generic icon |
| A2 | Calibrate, then tilt-aim a photo at each corner of the Mac screen | Each card lands within about 15% of the aimed corner |
| A3 | Wrist flick from the app, watching the preview dot (D27) | Card lands where the dot was, not on the top edge |
| A4 | Share › Flick-it from Photos with 1 photo, then 3 photos, then 3 files from Files (D28) | Flick-it listed each time; one flick lands a fanned stack |
| A5 | Share from Photos after calibrating (D31) | Aim preview shows the dot, not "Swipe angle aims" |
| A6 | Share a Safari page, then an Instagram link (D30 duplicate fix) | One card, one tab each |
| A7 | Flick two links 10 s apart (D42) | Second replaces the first in the same tab; first page stops playing. macOS asks once to allow browser control |
| A8 | Copy 3 photos, double Back Tap (D35); run it again with the screen open | Opens armed with the 3 photos; repeat doesn't swap sheets or carry the old result |
| A9 | Desk (D34): land 4 cards, hover ×, Command-click 2, Delete; pill clears the rest | Cards go, files stay in `~/Downloads/Flick-it/` |
| A10 | Desk overlay by eye: fly-in, drag, drag out to Finder, context menu, ⌃⌥⌘D | All work; Reduce Motion skips the fly-in |
| A11 | Hands-free (D33): open the share sheet, don't touch, flick; wait 30 s, tap, flick | Sends both times |

## Session B: around the house (30 min, Mac + iPhone)

| # | Test | Pass |
|---|---|---|
| B1 | Photo from next to the Mac, then from the farthest room (D29, D32) | Status line names the route and speed; near uses `awdl0` |
| B2 | 4-photo batch, walk out of range mid-send, walk back (D30) | "Reconnected once"; every photo lands exactly once |
| B3 | Same batch, toggle iPhone Wi-Fi off and on mid-send | Same as B2, or a clear error; never a duplicate or a corrupt file |
| B4 | 500 MB+ 4K video from the app, then from the Share Extension | Both land, SHA-256 matches in the Mac log, the extension doesn't get killed |
| B5 | Phone in pocket while walking 5 min with Flick-it open | No send (misfire) |
| B6 | Mac asleep (lid closed 2 min), open it, flick | Lands within a few seconds of the Mac waking |

## Session C: hostile networks (20 min, Mac + iPhone)

| # | Test | Pass |
|---|---|---|
| C1 | Mac on Ethernet or with Wi-Fi off, iPhone on Wi-Fi | Either lands via AWDL or says clearly why not |
| C2 | Café or guest Wi-Fi with client isolation (or phone hotspot with Mac joined) | Lands over the direct link, or a clear error naming the route |
| C3 | Tailscale on for both, then off | No change in behaviour on the shared Wi-Fi |

## Session D: Windows PC (40 min, PC + iPhone, Mac on too)

| # | Test | Pass |
|---|---|---|
| D1 | PC_BRIEF items 0 to 6 (stays running, icon, Explorer restart, unclean end, sleep/wake, heartbeat, focus-free cards) | All pass in the PC session's report |
| D2 | iPhone sees Mac and PC; pick the PC, flick a photo, a PDF, a link | All land on the PC; result names the PC; link opens in a browser |
| D3 | Switch back to the Mac, flick | Lands on the Mac; the old "Landed on" result is cleared |
| D4 | 3-photo batch to the PC (the 4 Dec no-answer case) | All 3 land; if not, the PC log shows why |
| D5 | Auto-accept off on the PC, flick, decline; flick, wait 60 s | Decline sends nothing; timeout declines |
| D6 | Leave the PC app running overnight with a few flicks the next morning | Still running; `alive:` lines all night; no "ended without a clean quit" |

## Session E: a week of everyday use

| # | Test | Pass |
|---|---|---|
| E1 | Use Flick-it for real for 7 days, both computers | Every failure noted with time and what was sent |
| E2 | Day 7: the free signing lapses; refresh with `Tools/refresh-iphone.sh` | App opens again; pairings kept |

## Reporting back

Send the Mac session: the ticked sheet, the failure times, `build/diag`, and the PC's `flickit.log`. Each failure becomes a numbered item in `PROGRESS.md` with its cause, or "cause unknown" with what the logs show.
