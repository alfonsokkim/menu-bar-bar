# Menu Bar Bar

<img src="Assets/logo.svg" alt="Menu Bar Bar's curved shelf silhouette" width="128" height="128">

A menu bar inside your menu bar. Tuck less-used Mac utilities behind a chevron and open them from a curved shelf that shows the wallpaper below it.

![Menu Bar Bar open on macOS](docs/screenshots/bundle.png)

**Early preview.** Built and tested on Apple Silicon with macOS 26. The app targets macOS 14 through 26; macOS 27 is not supported. Native drag transfers are still experimental and may briefly hide or pause the pointer. See [known limitations](#known-limitations) before installing.

## Install and run

[Download Menu Bar Bar for Apple Silicon](https://github.com/alfonsokkim/menu-bar-bar/releases/latest/download/Menu-Bar-Bar-mac.zip).

Unzip the download, move **Menu Bar Bar.app** to Applications, and open it. This download is signed with Developer ID, notarized by Apple, and includes its notarization ticket. It does not require Xcode, Swift, or an Apple developer account. macOS may ask you to confirm **Open** on first launch; Screen Recording and Accessibility still need to be enabled separately.

If Menu Bar Bar is already installed, quit it and replace that same app bundle rather than keeping multiple copies. Switching from a local source build to the signed download may require granting permissions again.

If you use Claude Code, run:

```sh
claude 'install and run https://github.com/alfonsokkim/menu-bar-bar following its readme'
```

Use the download above on Apple Silicon. Intel users and developers can build from source below; Intel Macs remain unverified.

### Build from source

You need the Xcode Command Line Tools and Swift 6.2 or newer (`swift --version`). If the installed tools have an older Swift version, install a newer Xcode release and select its toolchain. No Apple developer account or personal signing certificate is required.

```sh
git clone https://github.com/alfonsokkim/menu-bar-bar.git
cd menu-bar-bar
./build.sh
mkdir -p "$HOME/Applications"
ditto "dist/Menu Bar Bar.app" "$HOME/Applications/Menu Bar Bar.app"
open "$HOME/Applications/Menu Bar Bar.app"
```

If Menu Bar Bar is already installed, quit it and update that same app bundle rather than keeping multiple copies. The build script signs locally with an ad-hoc signature. Source builds are not notarized by Apple. An optional `MENUBARBAR_SIGN_IDENTITY` environment variable lets you sign with your own certificate. Rebuilding with a different signature can require granting permissions again.

### First launch

1. Enable **Screen Recording** and **Accessibility** from Menu Bar Bar's setup window. macOS may require you to quit and reopen the app after changing Screen Recording access. Grant these permissions directly in System Settings.
2. Click **Arrange**, then hold Command and drag the icons you want to bundle to the left of the divider. Keep your everyday icons on the right.
3. Click **Open bundle** or the chevron to collapse those originals into the shelf.

Open at login is optional. Right-click the chevron for Settings, arrangement mode, and Quit. Quitting restores the hidden icons.

## Using the bundle

- Click the chevron to open it. Click outside or press Escape to close it.
- Click a bundled icon to open its menu. Standard accessible menus appear below the shelf. Apps without one, such as Electron context menus and custom popovers, open from their real icon: Menu Bar Bar moves it beside the chevron while its menu is open, then returns it to the same place in the bundle.
- Hold Command and drop a native menu bar icon onto the chevron to add it.
- Command-drag inside the shelf to reorder its icons.
- Command-drag out onto the menu bar to return an icon. Empty space left of the chevron targets its left side; gaps among icons on the right target that gap.
- Use **Add an icon…** in Settings or **Move to Menu Bar** in an icon's context menu as alternatives to dragging.
- Icons from newly opened apps stay visible. macOS adds a new icon at the far left of the menu bar, inside the hidden bundle, so Menu Bar Bar moves it beside the chevron a few seconds after it appears. Command-drag it onto the chevron if you want it bundled. Icons that were already there, or that you placed in the bundle, stay where they are. If an icon cannot be moved, it stays in the bundle with a dot on its shelf icon and on the chevron until you next open the shelf. Turn off **Show new menu bar icons** in Settings to keep new icons in the bundle, marked the same way.

The shelf follows the actual menu bar height and each icon's native spacing. Its background follows the desktop wallpaper or the native fullscreen backdrop at the shelf’s position, with a short fade above the shelf to cover the native background shadow. On the desktop it also recreates the shading macOS draws beneath the menu bar, so the shelf matches light wallpapers too. The shelf closes when that display’s menu bar hides. The fade sits behind native status icons. The shelf stays within the native status-item area and scrolls horizontally when its icons need more room, keeping application menus clear. If that display’s menu bounds cannot be measured safely, the shelf opens below the menu bar without the overlap. The shelf body stays sharp and unfiltered. It covers application windows underneath, giving the effect of a window through to the desktop. The wallpaper refreshes with the icon scan, approximately every two seconds while open. If wallpaper capture is unavailable, a plain background keeps the apps below hidden. The chevron stays in the menu bar and morphs from down to up while the shelf is open. Click it again to close the shelf and return it to down. Reduce Motion switches the arrow instantly and uses a short fade for the shelf.

## Privacy and permissions

Screen Recording supplies the real icon previews and a narrow strip of the display’s wallpaper. The wallpaper is captured separately from application windows and desktop icons. Images are processed in memory on your Mac, refreshed while the shelf is open or icons are being arranged, and are not saved or uploaded by the app. If macOS returns an empty capture, Menu Bar Bar keeps the last visible native image. If none is available yet, a small monochrome waiting indicator appears until capture recovers; application logos are never substituted. macOS may display its screen-capture indicator while this is active.

Accessibility lets Menu Bar Bar invoke the original menus and move native status items. While running, the app monitors mouse events to recognise Command-drags and clicks outside the shelf. Additional mouse event taps are active briefly during native transfers. It does not record typed text. Local macOS diagnostic logs include cursor positions and transfer state for troubleshooting. There are no accounts, analytics, or network services in the app.

## Known limitations

- This is an early preview, not a polished release. Some drag transfers can fail to land in the requested position. Use Arrange if that happens.
- Brief cursor hiding is part of native relocation. Intermittent sticky or invisible-pointer reports are still under investigation; the current build has not established a complete fix.
- The latest left/right drop placement passes geometry tests but still needs broader physical testing.
- Only macOS 26 on Apple Silicon has been tested live. Other supported macOS versions and Intel Macs are unverified.
- macOS 27 changes menu bar internals and is not supported by this backend.
- Very crowded bars, the notch, fullscreen, auto-hidden menu bars, system-only items, and apps without accessible menus can limit functionality.
- An icon that macOS blocks never reaches the menu bar, so Menu Bar Bar cannot show it. Check **System Settings > Menu Bar > Allow in the Menu Bar**. macOS can file an app's icon under the app that launched it, such as a terminal, so the icon follows that app's switch there.
- After updating, apps that were not running at the time and whose icons were bundled before may appear beside the chevron once. Command-drag them back onto the chevron.
- Opening an app without an accessible menu moves its real icon beside the chevron and back, which briefly borrows the pointer like other native moves. Apps that toggle their popup on any mouse-down can show it for a moment as the icon returns. Distinct secondary-click actions are not supported.
- The app uses private macOS window and cursor APIs. Future macOS updates may break these behaviours.

## Development

```sh
swift test
./build.sh
```

`Sources/Tray` contains the AppKit app. `Sources/TrayCore` contains geometry, ordering, and event-accounting logic with unit tests in `Tests/TrayCoreTests`.

For a separately signed, notarized download, build first, then use your own Developer ID Application certificate and a configured `notarytool` Keychain profile:

```sh
export MENUBARBAR_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export MENUBARBAR_NOTARY_PROFILE='your-notarytool-keychain-profile'
./scripts/package-release.sh
```

The packaging script verifies signing and Apple's notarization result before producing a ZIP. It keeps signing credentials outside the repository. Published binaries and their SHA-256 checksums are available on the [releases page](https://github.com/alfonsokkim/menu-bar-bar/releases).
