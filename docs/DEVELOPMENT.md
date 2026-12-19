# 开发指南 · Development

## 运行 · Run

使用 Xcode 27.1 打开已提交的工程。最低系统版本为 iOS 17，编译书本模式需要 iOS 27.1 SDK。模拟器使用内置下载引擎即可，无需 GitHub 密钥。

The checked-in project builds with Xcode 27.1. The iOS 17 deployment target is independent of the SDK needed to compile the hinge API. Run this from the repository root to check a simulator build.

```sh
xcodebuild -project SwiftDL.xcodeproj -scheme SwiftDL -configuration Debug \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

## 签名与登录 · Signing and GitHub

1. 真机签名时，给主应用和两个扩展选择自己的开发团队。更换 Bundle ID，并保留扩展的主应用前缀。在代码和配置中同步替换 App Group 标识。系统 DNS 需要相应的签名能力。
2. 如需官网登录，在 [GitHub 开发者设置](https://github.com/settings/applications/new) 注册自己的 OAuth App，开启 Device Flow。将公开 Client ID 填到主目标的 `GITHUB_OAUTH_CLIENT_ID`。不要填写 Client Secret。未配置时，公开仓库浏览仍可用。
3. 使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 维护工程时，先修改 `project.yml` 再运行 `xcodegen generate`。检查生成的变更，勿提交个人配置。

Use your own signing team, unique bundle identifiers and matching App Group across the app and extensions. Sign with the DNS Settings entitlement for the optional system resolver. For GitHub sign-in, enable Device Flow on your own OAuth app and set the main target’s `GITHUB_OAUTH_CLIENT_ID`. Never ship a client secret. The Star and Fork option requests `public_repo`, which includes write access to public repositories.

The login view uses an ephemeral WebKit store. During login, a loopback-only CONNECT listener tries multiple routes to GitHub. The web view still validates the GitHub HTTPS certificate. Alternate DNS providers may receive domain queries. No system proxy is required. If you regenerate the project, change `project.yml` first.

## 检查 · Checks

Run `bash Tests/check.sh` on macOS with Swift 6, Node.js and Python 3. Network tests are opt-in. To run them, compile the GitHub route test and pass `--live` to its binary. The separate WebKit fixture in `Tests/DeviceCodeFill.swift` needs a graphical session.

## 代码结构 · Source map

| Path | Purpose |
| --- | --- |
| [SwiftDL](../Sources/SwiftDL) | SwiftUI screens, transfer engine, GitHub integration |
| [Safari](../Sources/Safari) | Safari Web Extension and link handoff |
| [Widget](../Sources/Widget) | WidgetKit and Live Activities |
| [Shared](../Sources/Shared) | Shared models and localizations |
| [Tests](../Tests) | Offline API fixtures, routing and localization checks |

## 小组件同步 · Widget sync

主应用和 Widget 必须拥有同一个有效 App Group。打开设置并点“同步小组件”可重新写入进度快照。若提示无法访问共享组，请检查重签后的权限。等待小组件读取表示已写入但还没收到读取回执。

The app and widget must be signed for the same App Group. Use **Sync widget** in Settings to write a new snapshot and request a timeline update. A successful read creates a timestamp in the shared container. WidgetKit controls refresh timing.
