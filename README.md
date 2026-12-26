# MacXplorer

**MacXplorer** is a better file explorer for Mac: a fast, keyboard-friendly file manager for macOS, inspired by GNOME Files and written in SwiftUI.

## Features

- **Tabs and windows**: open folders in new tabs or windows, and switch tabs from the keyboard.
- **List and grid views**: sort by name, size, type or date modified, and zoom in or out.
- **Sidebar**: Home, Recent, Starred, Trash, your bookmarks, and mounted drives under Other Locations.
- **Path bar**: click any part of the path, or type a location directly (⌘L).
- **Search**: just start typing, and filter by kind (folders, documents, pictures, music, videos, archives).
- **File operations**: cut, copy, paste, rename, make links, move to trash or delete permanently, with undo and redo.
- **Name clashes**: when a copy or move meets a name that is taken, choose Merge (folders), Keep Both, Replace or Skip, for one item or all of them. Replaced items go to the Trash.
- **Restore from the Trash**: put items back where they came from, also ones trashed in Finder or on another drive.
- **Progress**: copying, moving, compressing, extracting and deleting can be paused and stopped, and MacXplorer asks before quitting while one is running.
- **Compress and extract** archives.
- **Star files** and **bookmark folders**.
- **Open With** any app, **Open in Terminal**, **Show in Finder** and **Copy Location**.
- **Quick Look** preview with Space.
- **Properties** window with general info and permissions (⌘I).
- **New documents** from empty files or templates.
- **Show or hide** hidden files (⌃H).

Press **⌘?** in the app to see every keyboard shortcut.

## Install

1. Download `MacXplorer-<version>.dmg` from the [Releases](https://github.com/binnih/macxplorer/releases) page and open it.
2. Drag **MacXplorer** onto **Applications**.
3. Open MacXplorer from Applications. The first time, macOS blocks it, because the app isn't signed with an Apple Developer ID yet. Close the message, go to **System Settings › Privacy & Security**, scroll down and click **Open Anyway**, then confirm.

**Requirements:** macOS 15 or later on an Apple Silicon Mac.

**Updates:** once a day, when you open or switch to it, MacXplorer asks GitHub for the latest release and tells you if it's newer. You can also choose **MacXplorer › Check for Updates…**. It doesn't install anything: **Download** opens the release page.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`) with Swift 6.

```bash
git clone https://github.com/binnih/macxplorer.git
cd macxplorer
./build.sh
```

This creates `build/MacXplorer.app`. Options:

| Option      | What it does                                         |
|-------------|------------------------------------------------------|
| `--install` | Copies the app to `~/Applications`                    |
| `--dmg`     | Also makes `build/MacXplorer-<version>.dmg` to share |

`build.sh` uses the macOS 26 SDK from the Command Line Tools by default. To use another SDK, set `SDKROOT`, for example `SDKROOT=$(xcrun --show-sdk-path) ./build.sh`.

Run the tests with the same SDK. With only the Command Line Tools installed, plain `swift test` may pick a newer SDK that doesn't build:

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk swift test
```

GitHub runs them too, on every pull request and every push to `main`.

## Project layout

```
Package.swift          Swift package definition
build.sh               Builds the .app (and optionally the .dmg)
Resources/Info.plist   App bundle info (name, version, bundle ID)
Sources/MacXplorer/
  App.swift            App entry point, menus and commands
  Model/               Files, tabs, windows, file operations, services
  Views/               Browser window, sidebar, list/grid, dialogs
```

## Releasing a new version

Once, before the first release: make a signing certificate, so that an update keeps the Full Disk Access people gave the app. In **Keychain Access**, choose **Certificate Assistant › Create a Certificate…**, name it `MacXplorer Signing`, and pick **Self-Signed Root** and **Code Signing**. `build.sh` finds it by that name. Keep a backup (export it as a .p12 file): with a new certificate, everyone has to allow access again.

1. Update `CFBundleShortVersionString` (and `CFBundleVersion`) in `Resources/Info.plist`.
2. Run `./build.sh --dmg`.
3. Create a GitHub release tagged `v<version>` (for example `v1.2.2`) and attach the new `.dmg`. Installed copies offer it within a day. Drafts and pre-releases aren't offered.
