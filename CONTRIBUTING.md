# Contributing

Thanks for helping. Flick-it is a starter as much as an app: clear code, tests and written decisions matter more than features.

## Set up

1. Xcode 27.2 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`; set your `DEVELOPMENT_TEAM` and your own `FLICKIT_BUNDLE_PREFIX`.
3. `xcodegen generate`, then `Tools/ci.sh` (tests, every build and the release checks). It must pass with zero warnings.

## Changes

- Keep the hard rules: LAN only, no third-party dependencies, platform crypto only (CryptoKit on Apple, `System.Security.Cryptography` on Windows), and treat every incoming byte as hostile.
- Add or update tests with the change: `Packages/FlickCore/Tests` for protocol, crypto and gesture logic.
- Record decisions in [`Docs/DECISIONS.md`](Docs/DECISIONS.md): what, why and the evidence.
- Motion changes: record traces with the Motion Lab and add them as fixtures (`Tools/motion-pull.sh`); a file's name gives its expected flick count.
- Report security issues privately (see [`SECURITY.md`](SECURITY.md)).

## Ports

The Windows receiver (V2) lives in `windows/` and the Linux receiver (V3) plan in `linux/`; see `Docs/WINDOWS.md` and `Docs/LINUX.md` for the plans. Other implementations must pass the protocol test vectors and interoperate with `Tools/flick-send`.
