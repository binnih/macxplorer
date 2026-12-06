# macxplorer

A better file explorer for Mac. The app is called **Macmap**: a fast, keyboard-friendly file manager for macOS, inspired by GNOME Files and written in SwiftUI.

## Features

- **Tabs and windows**: open folders in new tabs or windows, and switch tabs from the keyboard.
- **List and grid views**: sort by name, size, type or date modified, and zoom in or out.
- **Sidebar**: Home, Recent, Starred, Trash, your bookmarks, and mounted drives under Other Locations.
- **Path bar**: click any part of the path, or type a location directly (⌘L).
- **Search**: just start typing, and filter by kind (folders, documents, pictures, music, videos, archives).
- **File operations**: cut, copy, paste, rename, make links, move to trash or delete permanently, with undo and redo.
- **Transfer progress**: copies and moves can be paused and cancelled, and Macmap asks before quitting while one is running.
- **Compress and extract** archives.
- **Star files** and **bookmark folders**.
- **Open With** any app, **Open in Terminal**, **Show in Finder** and **Copy Location**.
- **Quick Look** preview with Space.
- **Properties** window with general info and permissions (⌘I).
- **New documents** from empty files or templates.
- **Show or hide** hidden files (⌃H).

Press **⌘?** in the app to see every keyboard shortcut.

## Install

1. Download `Macmap-<version>.dmg` from the [Releases](https://github.com/binnih/macxplorer/releases) page and open it.
2. Drag **Macmap** onto **Applications**.
3. The first time, right-click Macmap in Applications, choose **Open**, then confirm. The app isn't signed with an Apple Developer ID yet, so macOS asks once.

**Requirements:** macOS 15 or later on an Apple Silicon Mac.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`) with Swift 6.

```bash
git clone https://github.com/binnih/macxplorer.git
cd macxplorer
./build.sh
```

This creates `build/Macmap.app`. Options:

| Option      | What it does                                              |
|-------------|-----------------------------------------------------------|
| `--install` | Copies the app to `~/Applications`                         |
| `--dmg`     | Also makes `build/Macmap-<version>.dmg` for distribution    |

`build.sh` uses the macOS 26 SDK from the Command Line Tools by default. To use another SDK, set `SDKROOT`, for example `SDKROOT=$(xcrun --show-sdk-path) ./build.sh`.

## Project layout

```
Package.swift          Swift package definition
build.sh               Builds the .app (and optionally the .dmg)
Resources/Info.plist   App bundle info (name, version, bundle ID)
Sources/Macmap/
  App.swift            App entry point, menus and commands
  Model/               Files, tabs, windows, file operations, services
  Views/               Browser window, sidebar, list/grid, dialogs
```

## Releasing a new version

1. Update `CFBundleShortVersionString` (and `CFBundleVersion`) in `Resources/Info.plist`.
2. Run `./build.sh --dmg`.
3. Create a GitHub release and attach the new `.dmg`.
