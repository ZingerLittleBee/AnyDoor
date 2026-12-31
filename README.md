<div align="center">

<img src="docs/images/icon.webp" width="112" height="112" alt="AnyDoor app icon">

# AnyDoor

**One key. Any door.**

App hotkeys, a command palette, screenshots, clipboard history, translation,
window layouts, and system toggles, all in one Mac menu bar app.

**[Download for macOS](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)** ·
[Website](https://anydoor.dev) ·
[All features](docs/features.md) ·
[简体中文](README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/ZingerLittleBee/AnyDoor?style=flat-square&cacheSeconds=3600)](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/ZingerLittleBee/AnyDoor/total?style=flat-square&cacheSeconds=3600)](https://github.com/ZingerLittleBee/AnyDoor/releases)
[![Platform](https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white&style=flat-square)](#install)
[![License](https://img.shields.io/github/license/ZingerLittleBee/AnyDoor?style=flat-square&cacheSeconds=3600)](LICENSE)

</div>

![AnyDoor on a Mac desktop: the menu bar panel on the right, the command palette on the left, and clipboard history along the bottom](docs/images/en/hero.webp)

<p align="center">Free and open source. No account, no telemetry. Runs natively on Apple silicon and Intel.</p>

## Open anything with a key

| ![App shortcuts listed next to the panel, each with its hotkey](docs/images/en/app-shortcuts.webp) | ![The command palette searching for "half" and listing window layouts](docs/images/en/command-palette.webp) |
| --- | --- |
| **App shortcuts.** Give each app a hotkey. Press it to open the app, press it again to hide it. | **Command palette.** Search apps, commands, listening ports, and your own links from one field. |
| ![The command palette converting 100 US dollars to euros](docs/images/en/conversion.webp) | ![Seventeen window layouts with their hotkeys](docs/images/en/window-layout.webp) |
| **Answers as you type.** Math, units, currencies, time zones, hashes, and JSON. Press Return to copy the result. | **Window layouts.** Snap a window to halves, thirds, or quarters, or send it to another display. |

## Capture, mark up, share

![The annotation editor with an arrow, a rectangle, numbered steps, and a pixelated email address](docs/images/en/annotation.webp)

Arrows, text, numbered steps, blur, and crop are ready as soon as you take the
shot. Copy it, save it, or pin it on top of your other windows.

| ![A selected screen region with the capture toolbar below it](docs/images/en/capture.webp) | ![Image Conversion comparing a PNG with a much smaller HEIC result](docs/images/en/image-conversion.webp) |
| --- | --- |
| **One selection, six tools.** Region, window, full screen, timer, scrolling capture, and recording to MOV, MP4, or GIF. | **Image conversion.** Compare the original with the exact result before saving, or set a target file size. |

## Find what you copied

![Clipboard history showing an email address, a QR code, notes, a color, and an image](docs/images/en/clipboard.webp)

Text, images, files, colors, and QR codes stay searchable, including the text
inside images if you turn that on. History is encrypted on your Mac with a key
that never leaves its Keychain.

## Translate in place

<table>
  <tr>
    <td width="50%"><img src="docs/images/en/translation.webp" alt="One sentence translated by Apple and Bing side by side"></td>
    <td width="50%">
      <p>Translate typed text, the current selection, or any text on screen.</p>
      <p>Compare results side by side from Apple's on-device translation, Google, Bing, DeepL, OpenAI, DeepSeek, Gemini, Ollama, and other OpenAI-compatible services.</p>
      <p>Your API keys are stored in the macOS Keychain.</p>
    </td>
  </tr>
</table>

## See what your Mac is doing

| ![A searchable list of listening ports with their processes](docs/images/en/ports.webp) | ![Live load for performance and efficiency cores](docs/images/en/cpu.webp) |
| --- | --- |
| **Ports.** Find out what is listening on `:3000` and stop it. | **CPU.** Watch every core, and move heavy background work to the efficiency cores on Apple silicon. |

## Arrange the panel your way

| ![Settings with a live preview of the panel and a list of hidden commands](docs/images/en/panel-layout.webp) | ![Settings with a searchable list of hotkeys](docs/images/en/panel-hotkeys.webp) |
| --- | --- |
| **Layout.** Drag commands into order and hide the ones you don't use. | **Hotkeys.** Give almost any command its own hotkey, even a hidden one. |

## Also in the box

| Tool | What it does |
| --- | --- |
| **Text and QR recognition** | Copy text or a QR code's content straight from the screen |
| **Color picker** | Pick any pixel and copy its HEX value |
| **System toggles** | Dark Mode, mute, microphone, Dock, menu bar, desktop icons, and hidden files |
| **Keep Awake** | Stop the display and the Mac from sleeping |
| **Scheduled shutdown** | Shut down after a delay, with a warning you can cancel |
| **External display brightness** | Adjust each monitor with a slider or a hotkey |
| **Hyper Key** | Turn Caps Lock into an extra modifier key |
| **Keyboard lock** | Wipe the keyboard without typing anything |
| **Quicklinks** | Open sites, folders, and search templates by keyword |
| **Hosts and launchd managers** | Switch `/etc/hosts` profiles, and inspect or create launchd jobs |
| **Script plugins** | Add your own commands to the palette in TypeScript |
| **Sync and backup** | Share settings through a cloud folder or WebDAV, and selected clipboard tags through iCloud |

Every feature is described in detail in the [feature reference](docs/features.md).

## Install

1. Download the `.dmg` from the
   [latest release](https://github.com/ZingerLittleBee/AnyDoor/releases/latest)
   and drag AnyDoor to Applications.
2. Open it. AnyDoor lives in the menu bar and has no Dock icon.
3. Allow Accessibility when asked, so hotkeys work in every app.
4. Open **Settings → Panel → Hotkeys**, click **Add App**, and record your first
   hotkey.

Releases are signed with Developer ID, notarized by Apple, and keep themselves
up to date. AnyDoor needs macOS 14 or later. On macOS 26 it uses Liquid Glass.

| Permission | What it is for |
| --- | --- |
| Accessibility | Global hotkeys, window layouts, and reading the selected text |
| Screen Recording | Screenshots, recordings, and text or QR recognition |
| Automation | System actions such as Dark Mode and emptying the Trash |

## Privacy

AnyDoor has no account, analytics, or telemetry. It goes online only for update
checks and for features that need it: online translation services, exchange
rates, Quicklink icons, plugins, and the sync options you turn on.

## Documentation

- [Feature reference](docs/features.md)
- [Plugins](docs/plugins.md) and the [plugin author guide](tooling/README.md)
- [Config Sync](docs/config-sync.md) and [Clipboard Sync](docs/clipboard-sync.md)
- [Changelog](CHANGELOG.md)

## Build from source

[![CI](https://img.shields.io/github/actions/workflow/status/ZingerLittleBee/AnyDoor/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/ZingerLittleBee/AnyDoor/actions/workflows/ci.yml)

You need the Xcode version described in [Development](docs/development.md).

```bash
git clone https://github.com/ZingerLittleBee/AnyDoor.git
cd AnyDoor
make install
```

This builds AnyDoor and installs it to `/Applications/AnyDoor.app`. See
[CONTRIBUTING.md](CONTRIBUTING.md) before you open a pull request, and
[Releasing](docs/releasing.md) for how releases are made.

## Acknowledgements

AnyDoor includes code from these projects. Their full license texts are in
[THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md).

- [MonitorControl](https://github.com/MonitorControl/MonitorControl) (MIT): brightness control for external displays on Intel Macs, itself adapted from [reitermarkus](https://github.com/reitermarkus)'s work
- [Sparkle](https://sparkle-project.org/) (MIT): app updates
- [AskForPermission](https://github.com/riko2chen/AskForPermission) (MIT): Accessibility permission helper
- [libwebp](https://chromium.googlesource.com/webm/libwebp) (BSD-3-Clause): WebP encoding, through SDWebImage/libwebp-Xcode

## License

[MIT](LICENSE)
