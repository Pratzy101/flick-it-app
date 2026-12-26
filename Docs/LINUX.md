# Linux receiver (V3): plan

**Status:** plan only (24 Nov 2026). Windows (V2) comes first. Linux starts once the Windows headless receiver (W2) works, because it reuses most of it. Work happens in `linux/`.

The iPhone stays the sender and protocol v1 stays exactly as it is. Linux needs the same receiver as the Mac and Windows: pairing, receiving, and a desk where the desktop allows one.

## What carries over from Windows

| Part | Shared with Windows | Linux only |
|---|---|---|
| Protocol core (`Flickit.Core`: messages, framing, handshake, records) | All of it. It has no Windows code; it moves to a shared folder when Linux work starts, so both receivers reference it | Nothing |
| Crypto | The same .NET APIs: `X25519DiffieHellman`, `HKDF`, `ChaCha20Poly1305` | On Linux, .NET uses the system's OpenSSL. L0 runs `Flickit.VectorCheck` on each target distribution to confirm X25519 and ChaCha20-Poly1305 there |
| Receiver logic (sessions, resume, limits, timing log) | The W2 headless receiver | Nothing, as long as W2 keeps platform code behind three small seams: discovery, key storage and file safety |

## Mapping the Windows receiver to Linux

| Part | Windows (V2) | Linux (V3), proposed | Notes |
|---|---|---|---|
| Discovery | DNS-SD (`DnsServiceRegister`) through P/Invoke | Avahi, through its C client library (`libavahi-client`) by P/Invoke | Avahi runs on most desktop distributions. Same service type and TXT keys, plus `os=linux` |
| Network | The shared local network: every adapter, port 8765, DNS-SD on all interfaces (D45, D46) | Proposed: the same, no hotspot (D46) | There is no direct link, so flicks go through the router and the radio decides the speed. Only paired devices with a pinned key get past the handshake |
| Firewall | Windows Firewall allows the app on Private networks only | ufw or firewalld may block the port | The app can't open it without root, so setup gives the one command to run. Allow it for the home network only |
| Identity and pins | DPAPI (`ProtectedData`) | The Secret Service (GNOME Keyring, KWallet) through `libsecret` where it runs; otherwise a file only the user can read (mode 0600) under `$XDG_DATA_HOME/flickit` | Same trust rules: pin on pair, refuse unknown keys |
| Received files | Downloads\Flick-it, Mark of the Web | `~/Downloads/Flick-it` (`XDG_DOWNLOAD_DIR`), written without the execute bit | Linux has no quarantine flag. Executables, scripts, `.desktop` launchers and packages are revealed in the file manager, never opened |
| Desk | One top-most layered window per card | X11: one borderless always-on-top window per card. Wayland: only compositors with the layer-shell protocol (KDE Plasma, Sway, Hyprland) allow an overlay | GNOME's compositor didn't support layer-shell when this was written, so on GNOME under Wayland the cards go in an ordinary window. L3 checks again |
| Status icon | `Shell_NotifyIcon` | StatusNotifierItem over D-Bus | KDE shows it; GNOME needs an extension. Fallback: the app window plus desktop notifications |
| Packaging | MSIX | Source first; later Flatpak or a tarball | A Flatpak needs network and Downloads permissions |

## The open question: the desktop UI

.NET has no first-party UI toolkit on Linux: WinUI is Windows-only and MAUI doesn't target Linux. Recommendation: **ship headless first (L1, L2) and choose the UI at L3**, once the receiver works and the desk limits above have been tried on real desktops.

| Option | For | Against |
|---|---|---|
| GTK 4 through our own thin P/Invoke bindings | No third-party code; native on GNOME | The most work: bindings to write and maintain |
| Avalonia | Mature .NET UI on Linux; could share UI with Windows | Third-party (MIT): needs your exception to the no-third-party rule |
| Headless daemon with desktop notifications | Smallest; reuses W2 almost as is | No desk: items land in Downloads with a notification |

## Milestones

1. **L0, core on Linux:** `Flickit.VectorCheck` reproduces every vector on x64 and arm64. An arm64 virtual machine on the Mac covers arm64.
2. **L1, headless receiver:** W2's console receiver with Avahi discovery, Linux key storage and file safety. `Tools/flick-send` on the Mac sends to it, with the same checks as `Tools/e2e-mac.sh` and the per-item timing log.
3. **L2, iPhone to Linux:** pair, then photos, a batch, a link and text, with the timing table from `Docs/WINDOWS.md` filled in.
4. **L3, desktop app:** the UI choice above, the desk where the compositor allows it, the status icon, the pairing window with the code.
5. **L4, packaging:** source first, then Flatpak or a tarball.

## What V3 needs from you

- **A Linux machine** on the same Wi-Fi network as the iPhone (from L1 on). A virtual machine on the Mac is enough for L0 only.
- **Which distributions and desktops to support first.** Proposed: Ubuntu LTS with GNOME and Fedora with KDE Plasma, which covers both Wayland desk cases.
- **The UI choice at L3.**
- Downloads (the .NET SDK, a VM image) need your go first, as always.

## Changes on the iPhone side

The same as for Windows: say "computer" where the text means any receiver, and read `os` from the TXT record to pick the icon. Nothing in the protocol changes.
