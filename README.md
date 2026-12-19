<div align="center">
  <img src="Sources/SwiftDL/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="100" alt="SwiftDL">
  <h1>SwiftDL</h1>
    <p><strong>为 iPhone 和 iPad 打造的原生多线程下载器</strong></p>
  <p>最高 1,024 段 · 最多 16 路并行 · 断点续传 · GitHub 加速</p>
  <p>Native multi-threaded downloads for iOS and iPadOS with Safari integration and Live Activities.</p>
  <p><a href="https://github.com/lkg-0111/SwiftDL/releases/latest"><strong>下载最新版 IPA →</strong></a></p>
<p>
    <img alt="iOS 17+" src="https://img.shields.io/badge/iOS-17%2B-17171C">
    <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138">
    <img alt="SwiftUI" src="https://img.shields.io/badge/UI-SwiftUI-6451EF">
    <a href="LICENSE"><img alt="MIT" src="https://img.shields.io/badge/License-MIT-26845A"></a>
  </p>
  <b>简体中文</b> · <a href="README.en.md">English</a> · <a href="#从源码运行">从源码运行</a> · <a href="https://github.com/lkg-0111/SwiftDL/issues">反馈问题</a>
</div>

<br>

<div align="center">
  <img src="docs/downloads.png" width="36%" alt="下载中心，分段选择和实时速度">
  &nbsp;&nbsp;&nbsp;
  <img src="docs/github.png" width="36%" alt="GitHub 仓库搜索与下载设置">
</div>

## 从一个仓库名开始

在 GitHub 页输入 `aria2/aria2`，打开 **Releases**，点选附件加入下载队列。只记得作者名？试试 `@octocat`。也可以直接粘贴仓库、文件或版本链接。浏览公开仓库无需登录。

| 场景 | SwiftDL 可以做什么 |
| --- | --- |
| 在 Safari 看到文件 | 通过扩展将支持的下载链接交给 SwiftDL，也可以直接粘贴网址 |
| 下载大文件 | 选择分段预设，查看实时速度、峰值和实际连接数。服务器支持 Range 时可分段下载 |
| 连接中断 | 自动重试，复用可用的分段进度。队列中可取消任务，文件页可删除本地文件 |
| GitHub 附件下载缓慢 | 可选公开镜像测速与直连回退，高速模式最多使用 16 路连接 |
| 离开下载页面 | 在锁屏、支持灵动岛的设备和小组件查看进度。刷新频率受系统调度影响 |
| 使用 iPad 或远程下载机 | 宽屏并排显示下载与浏览界面，也可将任务交给自己的 Aria2 Next 服务 |

分段预设最高 **1,024**。实际并发取决于文件大小、服务器和网络限制。建议从默认 8 段开始。后台持续下载和镜像速度均无法保证。

## 从源码运行

[下载最新版 IPA 和源码](https://github.com/lkg-0111/SwiftDL/releases/latest)。IPA 需自行签名。覆盖安装时请保持相同的签名账号和应用标识，并保留扩展。使用支持 Swift 6 和项目所用 SDK 的 Xcode，部署目标为 iOS / iPadOS 17 及以上。已在 Xcode 27.1 编译通过，书本模式需要 iOS 27.1 SDK。

```sh
git clone https://github.com/lkg-0111/SwiftDL.git
cd SwiftDL
open SwiftDL.xcodeproj
```

选择 **SwiftDL** 方案和 iPhone 模拟器，按 **⌘R**。项目已包含 Xcode 工程，无需先装 XcodeGen。真机签名、GitHub 登录、扩展配置和测试见 [开发指南](docs/DEVELOPMENT.md)。

## 使用前了解

- **镜像**会看到请求的公开 URL。私有仓库、带令牌的链接或临时签名网址请关闭镜像。下载后建议核对发布者提供的校验值。
- **登录**使用 GitHub 设备授权。公开版需开发者配置自己的 OAuth App。开启 Star 与 Fork 会请求包含公开仓库写权限的 `public_repo`。请仅在 GitHub 官网确认授权。
- **远程下载**的文件保存在运行 Aria2 的机器上。SwiftDL 不内置该引擎。RPC 配置保存在应用偏好设置中，请使用可信网络和专用密钥。
- **Safari 与 DNS** 均为可选功能。仅授予所需的网站访问权限。启用系统 DNS 配置会影响其他使用系统解析的应用对 GitHub 相关域名的查询。

## 参与开发

欢迎提交复现步骤、翻译改进和 Pull Request。反馈下载问题时请附系统版本、文件大小、分段数和服务器是否支持 Range，记得删去令牌、设备码和签名参数。

分段下载设计参考了 [Rayburst](https://github.com/AnInsomniacy/rayburst) 的使用体验。SwiftDL 独立开发，与 GitHub、Apple 或 Rayburst 无隶属关系。

[MIT License](LICENSE) © 2026 lkg-0111 and SwiftDL contributors
