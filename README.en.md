<div align="center">
  <img src="Sources/SwiftDL/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="96" alt="SwiftDL">
  <h1>SwiftDL</h1>
  <strong>A native multi-threaded download manager for iPhone and iPad</strong>
  <p>Up to 1,024 segments · Up to 16 parallel workers · Resume interrupted downloads · GitHub Releases</p>
  <p><a href="https://github.com/lkg-0111/SwiftDL/releases/latest"><strong>Download the latest IPA →</strong></a></p>
  <p>SwiftUI · iOS 17+ · iPadOS · MIT</p>
  <a href="README.md">简体中文</a> · <b>English</b> · <a href="docs/DEVELOPMENT.md">Build guide</a>
</div>

<br>

<div align="center">
  <img src="docs/downloads.png" width="36%" alt="Download queue and speed">
  &nbsp;&nbsp;&nbsp;
  <img src="docs/github.png" width="36%" alt="GitHub repository browser">
</div>

## Try it

Type `aria2/aria2` in the GitHub tab, open **Releases** and choose an asset. Try `@octocat` to browse by author, or paste a file link. Public browsing works without signing in.

- **Downloads** — Hand off supported links from Safari, track throughput and retry interrupted transfers. Servers that support HTTP ranges can reuse saved segments.
- **GitHub** — Read source files, browse branches and download releases. Optional mirror selection measures public endpoints and falls back to GitHub. High-speed mode allows up to 16 GitHub connections.
- **iOS** — Follow progress on the Lock Screen, Dynamic Island and widgets. The system controls refresh timing and background execution. Larger layouts keep downloads alongside the current view.
- **Remote jobs** — Send downloads to your own Aria2 Next JSON-RPC server. Files stay on the remote machine.

Start with eight segments. The 1,024-part setting is a ceiling, not a promise of 1,024 simultaneous transfers. File size, network conditions and server limits affect throughput.

## Build

[Download the IPA and source](https://github.com/lkg-0111/SwiftDL/releases/latest). Sign the IPA with your own account and keep both extensions. For updates, use the same account and bundle ID. Clone and open the included project in Xcode 27.1 with the iOS 27.1 SDK. Choose the SwiftDL scheme and an iPhone simulator, then press **⌘R**.

```sh
git clone https://github.com/lkg-0111/SwiftDL.git
cd SwiftDL
open SwiftDL.xcodeproj
```

See the [build guide](docs/DEVELOPMENT.md) for signing, OAuth and tests. The project includes ten interface languages.

## Privacy and contributions

Mirrors can log public URLs. Disable them for private or signed links and verify downloaded checksums. Only grant the Safari extension access to sites you use. The optional system DNS profile affects GitHub lookups in other apps. RPC preferences are stored in app defaults, so use a dedicated secret on a trusted network.

[Report a problem](https://github.com/lkg-0111/SwiftDL/issues) with your iOS version and steps to reproduce. Redact tokens, device codes and signed URLs. Translation fixes and pull requests are welcome.

Inspired by the segmented download controls in [Rayburst](https://github.com/AnInsomniacy/rayburst). SwiftDL is independent of GitHub, Apple and Rayburst.

[MIT License](LICENSE) © 2026 lkg-0111 and SwiftDL contributors
