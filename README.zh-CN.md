<div align="center">

<img src="docs/images/icon.webp" width="112" height="112" alt="AnyDoor 应用图标">

# AnyDoor

**一个键，打开任何一扇门。**

应用快捷键、命令面板、截图标注、剪贴板历史、翻译、窗口布局和系统开关，都在一个 Mac 菜单栏应用里。

**[下载 macOS 版](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)** ·
[官网](https://anydoor.dev) ·
[全部功能](docs/features.zh-CN.md) ·
[English](README.md)

[![Release](https://img.shields.io/github/v/release/ZingerLittleBee/AnyDoor?style=flat-square&cacheSeconds=3600)](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/ZingerLittleBee/AnyDoor/total?style=flat-square&cacheSeconds=3600)](https://github.com/ZingerLittleBee/AnyDoor/releases)
[![Platform](https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white&style=flat-square)](#安装)
[![License](https://img.shields.io/github/license/ZingerLittleBee/AnyDoor?style=flat-square&cacheSeconds=3600)](LICENSE)

</div>

![Mac 桌面上的 AnyDoor：右侧是菜单栏面板，左侧是命令面板，底部是剪贴板历史](docs/images/zh/hero.webp)

<p align="center">免费开源，无需账号，没有遥测。原生支持 Apple 芯片和 Intel。</p>

## 一个键打开

| ![面板旁边列出应用快捷键](docs/images/zh/app-shortcuts.webp) | ![在命令面板里搜索“半屏”，列出窗口布局命令](docs/images/zh/command-palette.webp) |
| --- | --- |
| **应用快捷键**：给每个应用设一个快捷键，按一下打开，再按一下隐藏。 | **命令面板**：在一个搜索框里找应用、命令、监听端口和你自己的链接。 |
| ![在命令面板里把 100 美元换算成人民币](docs/images/zh/conversion.webp) | ![17 种窗口布局和它们的快捷键](docs/images/zh/window-layout.webp) |
| **边输入边出结果**：算式、单位、汇率、时区、哈希和 JSON，按回车复制。 | **窗口布局**：把窗口放到半屏、三分之一或四分之一，也能移到另一台显示器。 |

## 截图、标注、分享

![标注编辑器：箭头、矩形、序号和打了马赛克的邮箱](docs/images/zh/annotation.webp)

截完图就能加箭头、文字、序号、模糊和裁剪，然后复制、保存，或钉在其他窗口上面。

| ![选中的屏幕区域和下方的截图工具栏](docs/images/zh/capture.webp) | ![图片格式转换：对比 PNG 原图和小得多的 HEIC 结果](docs/images/zh/image-conversion.webp) |
| --- | --- |
| **一次框选，六种工具**：区域、窗口、全屏、定时、滚动截图，以及录制 MOV、MP4 或 GIF。 | **图片转换**：保存前对比原图和实际结果，也可以指定目标体积。 |

## 找回复制过的内容

![剪贴板历史：邮箱、二维码、笔记、颜色和图片](docs/images/zh/clipboard.webp)

文字、图片、文件、颜色和二维码都能搜索，打开选项后还能搜到图片里的文字。历史在本机加密保存，密钥只在这台 Mac 的钥匙串里。

## 随手翻译

<table>
  <tr>
    <td width="50%"><img src="docs/images/zh/translation.webp" alt="同一句话由 Apple 和 Bing 并排翻译"></td>
    <td width="50%">
      <p>翻译输入的文字、选中的文字，或屏幕上的任何文字。</p>
      <p>并排比较多个服务的结果：Apple 本机翻译、Google、Bing、DeepL、OpenAI、DeepSeek、Gemini、Ollama，以及其他兼容 OpenAI 的服务。</p>
      <p>API key 保存在 macOS 钥匙串里。</p>
    </td>
  </tr>
</table>

## 看清 Mac 在忙什么

| ![可搜索的监听端口列表和对应进程](docs/images/zh/ports.webp) | ![性能核与能效核的实时负载](docs/images/zh/cpu.webp) |
| --- | --- |
| **端口**：查出谁占用了 `:3000`，直接结束它。 | **CPU**：查看每个核心的负载，在 Apple 芯片上把后台重活移到能效核。 |

## 面板由你安排

| ![设置里的面板预览和已隐藏的功能](docs/images/zh/panel-layout.webp) | ![设置里可搜索的快捷键列表](docs/images/zh/panel-hotkeys.webp) |
| --- | --- |
| **布局**：拖动调整顺序，隐藏用不到的功能。 | **快捷键**：几乎每个功能都能设快捷键，隐藏后仍然可用。 |

## 还有这些

| 功能 | 说明 |
| --- | --- |
| **屏幕取词和二维码** | 直接复制屏幕上的文字或二维码内容 |
| **屏幕取色** | 点一下像素，复制 HEX 色值 |
| **系统开关** | 深色模式、静音、麦克风、Dock、菜单栏、桌面图标和隐藏文件 |
| **保持唤醒** | 不让显示器和 Mac 进入睡眠 |
| **定时关机** | 到时间自动关机，关机前会提醒，可以取消 |
| **外接显示器亮度** | 用滑块或快捷键调节每台显示器 |
| **Hyper Key** | 把 Caps Lock 变成一个新的修饰键 |
| **禁用键盘** | 擦键盘时不会误触 |
| **快速入口** | 用关键词打开网站、文件夹和搜索模板 |
| **Hosts 和 launchd 管理** | 切换 `/etc/hosts` 配置，查看或创建 launchd 任务 |
| **脚本插件** | 用 TypeScript 给命令面板添加自己的命令 |
| **同步和备份** | 通过云盘文件夹或 WebDAV 同步设置，通过 iCloud 同步指定标签的剪贴板内容 |

每项功能的详细说明见[功能详解](docs/features.zh-CN.md)。

## 安装

1. 从[最新版本](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)下载 `.dmg`，把 AnyDoor 拖进“应用程序”。
2. 打开它。AnyDoor 在菜单栏里运行，不显示 Dock 图标。
3. 按提示允许“辅助功能”权限，快捷键才能在所有应用里生效。
4. 打开**设置 → 面板 → 快捷键**，点**添加应用**，录入第一个快捷键。

安装包使用 Developer ID 签名并经过 Apple 公证，之后会自动更新。需要 macOS 14 或更高版本，在 macOS 26 上使用 Liquid Glass 外观。

| 权限 | 用途 |
| --- | --- |
| 辅助功能 | 全局快捷键、窗口布局、读取选中的文字 |
| 屏幕录制 | 截图、录屏、识别屏幕上的文字和二维码 |
| 自动化 | 深色模式、清空废纸篓等系统操作 |

## 隐私

AnyDoor 没有账号、统计和遥测。只有检查更新，以及需要网络的功能才会联网：在线翻译服务、汇率、快速入口图标、插件，以及你主动开启的同步。

## 文档

- [功能详解](docs/features.zh-CN.md)
- [插件](docs/plugins.md)和[插件开发指南](tooling/README.md)（英文）
- [配置同步](docs/config-sync.md)和[剪贴板同步](docs/clipboard-sync.md)（英文）
- [更新日志](CHANGELOG.md)（英文）

## 从源码构建

[![CI](https://img.shields.io/github/actions/workflow/status/ZingerLittleBee/AnyDoor/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/ZingerLittleBee/AnyDoor/actions/workflows/ci.yml)

所需的 Xcode 版本见 [Development](docs/development.md)（英文）。

```bash
git clone https://github.com/ZingerLittleBee/AnyDoor.git
cd AnyDoor
make install
```

这会构建 AnyDoor 并安装到 `/Applications/AnyDoor.app`。提交 PR 前请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)，发布流程见 [Releasing](docs/releasing.md)（均为英文）。

## 致谢

AnyDoor 使用了以下项目的代码，完整许可证见 [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md)。

- [MonitorControl](https://github.com/MonitorControl/MonitorControl)（MIT）：Intel Mac 上的外接显示器亮度控制，改编自 [reitermarkus](https://github.com/reitermarkus) 的工作
- [Sparkle](https://sparkle-project.org/)（MIT）：应用更新
- [AskForPermission](https://github.com/riko2chen/AskForPermission)（MIT）：辅助功能权限引导
- [libwebp](https://chromium.googlesource.com/webm/libwebp)（BSD-3-Clause）：WebP 编码，经由 SDWebImage/libwebp-Xcode

## 许可证

[MIT](LICENSE)
