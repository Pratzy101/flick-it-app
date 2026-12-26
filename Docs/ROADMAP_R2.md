# Round 2 roadmap: seven features

Picked by the owner on 18 Dec 2026, in this order. Status: **Block A planned and written (18 Dec 2026, D50, D51); not yet verified on the PC or the iPhone.** Blocks B to D: picked, not planned in detail. Each block is planned, approved by the owner, then built.

## Why this order

Reliability first, because the owner lost the Windows link twice in two days (PROGRESS item 37). Then history, then the two-way features, and Android last, because it needs a new toolchain and online downloads.

## Block A: reliability (Windows first, then iPhone)

| # | Feature | What it means | Open questions for the owner |
|---|---|---|---|
| A1 | **Setup adds firewall rules** | `Flick-it Setup.exe` creates the two inbound rules the owner made by hand: the app's exe, and UDP 5353, both `-RemoteAddress LocalSubnet -Profile Any`. Uninstall removes them. The rules keep working when Windows flips the network to Public (it names it "NIFTY 2", "NIFTY 3" and so on, and defaults to Public each time) | Creating firewall rules needs admin, but Setup is per-user with no UAC prompt (D49). Choose one: a single UAC prompt for a small elevated step, the in-app button from A3 that elevates only when pressed, or printed instructions |
| A2 | **Connection doctor (iPhone)** | When a send fails, the phone says which case it is and shows the fix: "not visible on this network" (app not running, other network, discovery blocked), or "visible but no answer" (port blocked by the firewall), or "refused" (pairing). Builds on the D19 error text and the debug log | Whether it shows in the share sheet too, or only in the app |
| A3 | **Receiver health in the tray** (Windows, then Mac) | The tray menu shows the network name, its profile (Public/Private), whether the firewall rules exist, and whether port 8765 is listening, with a warning line and a "Fix" action | Whether the Mac gets the same (macOS has no Public/Private, only the Local Network permission and its own firewall) |

Evidence for A1 to A3 (17 and 18 Dec 2026): the iPhone logged "in browse list false" and a 10 s timeout on every send; `dns-sd -B _flickit._tcp` on the Mac found only the Mac; the PC had no Flick-it firewall rule and its Wi-Fi was Public. The two rules fixed it. `Docs/WINDOWS.md` § Security has the commands.

Installer I3 and I4 (`Docs/WINDOWS_INSTALLER.md`) are still open and come before A1 ships, since A1 changes Setup.

## Block B: transfer history

| # | Feature | What it means | Open questions |
|---|---|---|---|
| B1 | **Transfer history** on Mac and Windows | A list of every item received (name, type, size, sending device, time, saved path, link URL) that stays after desk cards are cleared. Search, reveal, open again, and clear history | How long to keep it (count or days); whether the iPhone keeps a sent list too |

Must not log file contents. Paths and names are untrusted input when shown (THREAT_MODEL).

## Block C: two-way

| # | Feature | What it means | Constraints to settle in the plan |
|---|---|---|---|
| C1 | **Mac sends to PC** | The Mac app also sends to paired Windows receivers: drag onto the menu-bar icon, and the share menu. Reuses FlickCore's sender (as `Tools/flick-send` does) | Pairing a Mac as a sender is new on Windows (pairing UI shows a Mac). Aiming: no tilt on a Mac, so cards land at a default spot or where the pointer was |
| C2 | **Send back to iPhone** | Mac or PC sends a file or link to the phone. The phone becomes a receiver | iOS only accepts connections while the app is open in the foreground (no background listener). Options: receive only with the app open, or a "Receive" screen. Where files go (Files app, Photos with permission). Needs a protocol decision (D-number) and new test vectors if records change |

## Block D: Android sender

| # | Feature | What it means | Constraints to settle in the plan |
|---|---|---|---|
| D1 | **Android sender** (phones and tablets) | A Kotlin app that discovers (`NsdManager`, `_flickit._tcp`), pairs and flicks to Mac and Windows with the same protocol, checked against `Docs/test-vectors/protocol-v1.json` as Windows was (W0) | Needs Android Studio and SDK downloads (online: owner's yes). "No third-party dependencies": X25519 (`XDH`, API 31+) and ChaCha20-Poly1305 (API 28+) are in the platform, HKDF is not; HKDF from the platform HMAC needs a decision recorded in DECISIONS (never hand-roll primitives). Minimum API level. Builds and device runs: which machine |

## Not picked this round

Auto-retry when a computer reappears, iPad layout, clipboard handoff, Linux receiver (V3, `Docs/LINUX.md`), Control Center button.
