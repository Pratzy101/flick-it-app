# Security

Flick-it moves files between your own devices, end-to-end encrypted, over your local network or the direct link. The design, the attacker model and the known residual risks are in [`Docs/THREAT_MODEL.md`](Docs/THREAT_MODEL.md); the protocol is in [`Docs/ARCHITECTURE.md`](Docs/ARCHITECTURE.md).

## Reporting a vulnerability

Please report security issues privately through GitHub's **Report a vulnerability** button on this repository (Security › Advisories), not in a public issue. Include what you found, how to reproduce it, and what an attacker gains. You'll get an answer within a week.

In scope:
- The pairing and session handshake (pinned keys, the six-digit comparison, the commitment).
- Record framing, limits and anything that lets a peer crash, hang or exhaust the receiver.
- Anything that lets an unpaired device send, read or learn more than `THREAT_MODEL.md` already lists.
- File handling on the Mac: names, quarantine, what opens and what is only revealed.

Out of scope: a paired device sending things you didn't want (it is trusted by design, see R7), and denial of service by someone on your network holding connection slots (R6, R16).

## Ground rules for changes

- Crypto comes from CryptoKit only; never hand-roll primitives.
- Every incoming byte is hostile until it passes validation.
- Security-relevant changes get a test in `SecurityTests.swift` and an entry in `Docs/DECISIONS.md`.
