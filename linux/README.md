# Flick-it for Linux (V3)

Nothing to build here yet. Plan and milestones: [`Docs/LINUX.md`](../Docs/LINUX.md).

The Linux receiver reuses the .NET protocol core (`windows/Flickit.Core` for now, moving to a shared folder when Linux work starts) and the Windows headless receiver (W2). This folder will hold only what is Linux-specific: Avahi discovery, key storage, file safety and, later, the desktop app.
