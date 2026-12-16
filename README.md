# SSTerm

**A cross-platform terminal with local shell, SSH, SFTP, and a built-in AI agent.**

## Features

- **Terminal** — Tabs and split panes, local shells, TrueColor, interactive TUI support, and customizable themes, fonts, cursor, and wallpaper.
- **SSH & SFTP** — Password or key authentication, SSH config import, jump hosts, port forwarding, file transfers, and remote file editing.
- **AI agent** — Multiple model providers, saved conversations, shell and file tools, MCP servers, custom skills, and command approval controls.
- **Platforms** — macOS, Windows, and Linux desktop; iOS and Android for SSH and SFTP.

## What's new in 1.10

- Expanded terminal compatibility with Kitty keyboard input, OSC 8 hyperlinks, configurable colors, pixel mouse coordinates, and additional control sequences.
- Improved terminal resizing, selection, copy and paste, and wide-character handling.
- Improved agent tool calling, provider support, task controls, and file edit review with backups and diffs.
- Added OpenCode providers and improved desktop panels and SFTP refresh behavior.

## Getting started

Requirements: Flutter SDK with Dart `^3.11.1`. macOS builds require Xcode command-line tools.

```sh
git clone <repository-url>
cd ssterm
flutter pub get
flutter run -d macos
```

Build for macOS with `flutter build macos`. Build output is in `build/macos/Build/Products/`.

## Built with

Flutter and Rust, with the vendored `xterm` renderer, `flutter_pty` bridge, and `dartssh2` SSH client.

## License

Apache 2.0
