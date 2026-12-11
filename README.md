# EdgeStash

[Chinese README](README_cn.md)

The application interface supports English and Simplified Chinese (following macOS language settings or an in-app switch in General → System). Project documentation and release notes use English.

Stash a window at the edge of a display and bring it back when you need it. EdgeStash is a local-only macOS menu-bar app.

The published build is Apple Silicon only. Intel Macs are not supported.

## Outer edges and shared edges

A display has two kinds of edges, and EdgeStash treats them differently.

An **outer edge** does not touch another screen. The window can slide off that side and leave the desktop. A thin marker stays on the edge so you can hover or click it back.

A **shared edge** is the line where two screens meet — the gap between a laptop and an external display, for example. Sliding a window “off” that side would put it on the neighbor, or leave it sitting on the seam. So EdgeStash asks macOS to minimize the window. It actually leaves the screen, and a marker stays on the display that owned it.

That shared-edge path needs macOS 26.4. On an older system, outer edges still work; shared edges will not stash, so a window is not tied to the wrong desktop.

## Requirements

- Apple Silicon Mac
- macOS 12 or later for outer-edge stashing
- macOS 26.4 or later if you want to stash on a shared edge

## Install

1. Download `EdgeStash.zip` from [Releases](https://github.com/aaaAlexanderaaa/edgestash/releases/latest).
2. Unzip and move `EdgeStash.app` to Applications.
3. Open the app and grant Accessibility (System Settings → Privacy & Security → Accessibility). Settings opens on its own when permission is missing; after you grant it, reopen from the menu-bar item.
4. If macOS says the developer cannot be verified, see [Apple’s guide to safely opening apps](https://support.apple.com/en-us/102445).

Homebrew installation is not available yet. The [release guide](docs/distribution.md)
covers signing, notarization, and Cask preparation.

## Use

1. In EdgeStash Settings, click **Choose Apps** in **General**, or open the **Apps** tab directly. Select a running app and turn on **Enable edge stash**.
2. Drag a window by its title bar until the window reaches an enabled left or right display edge. The pointer does not need to touch the edge. Release to stash the window.
3. Click or hover over the edge marker to bring the window back.

- The menu-bar item opens Settings for apps, edges, appearance, and shortcuts.
- An app shortcut toggles its existing stashes first. It captures an ordinary
  window only when that app has no stash.
- To bring back every stash across apps, choose **Expand All Stashed Windows**
  in the menu bar.

Before hiding a window, EdgeStash saves its position separately from your settings.
If it cannot save, the window stays visible. Open **General** in EdgeStash Settings
for details.

## Privacy

Everything stays on this Mac. No network, no telemetry, no screen capture. Accessibility is used only to move and restore windows.

For an occasional desktop freeze or sustained high WindowServer CPU, see [WindowServer diagnostics](docs/windowserver-diagnostic.md).

## Verify and build from source

On macOS or Linux with Swift 5.9 or later, run:

```bash
./scripts/check-expectations.sh
```

This checks presentation rules and replays display changes without opening the app.
On macOS, check the native adapters and stage the app:

```bash
./scripts/check-native-adapters.sh
./scripts/stage-app.sh
```

Quit any running EdgeStash before opening `dist/EdgeStash.app`. The zip is
`dist/EdgeStash.zip`.
