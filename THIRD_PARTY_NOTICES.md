# Third-party notices

The source code in this repository has no third-party dependencies, with one exception: the Windows desktop app (`windows/Flickit.App`) references **Microsoft.WindowsAppSDK** 1.6, restored from nuget.org at build time. Nothing third-party is committed to this repository.

Binaries you build yourself may redistribute these components:

| Component | When | License |
|---|---|---|
| .NET runtime | Self-contained Windows build (`-p:SelfContained=true`) | MIT, https://github.com/dotnet/runtime/blob/main/LICENSE.TXT |
| Windows App SDK runtime | Every `Flickit.App` build (`WindowsAppSDKSelfContained`) | MIT, https://github.com/microsoft/WindowsAppSDK/blob/main/LICENSE |

The Apple apps use only Apple's SDKs (SwiftUI, AppKit, Network, CryptoKit, Core Motion). The build tool XcodeGen is used to generate the Xcode project; it is not linked into the apps.

If you publish a Windows build, include this file with it.
