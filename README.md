# MilkyWayReborn
A multitasking tweak allow you to use various app on screen at once. This reborn version support iOS 15-26

# Preview
![](Preview.PNG)

# macOS-style windows
- **Title bar**: blurred (follows light/dark mode), traffic lights (close / minimize / full screen), app icon + app name.
  The title degrades gracefully when the window is narrow (icon + name -> icon only -> nothing) so the buttons never get clipped.
- **Shadow** behind every window.
- **Resize** from any of the 4 edges / 4 corners (invisible grab areas around the window), spring animated.
  Double-tap the title bar (or tap the green button) to toggle full screen.
- **Minimize** fades the window out toward a small floating Dock at the bottom of the screen; tap the app icon in the Dock to bring it back.
- **Open / close** are animated (fade + scale).

# Responsive resolution
The app's scene is resized to the window, so the app lays itself out for the real window size
(instead of being a scaled screenshot of the full screen).
- The app is never asked to lay out smaller than `MW_MIN_LOGICAL_W/H` (320 x 320 pt). If the window is smaller than that,
  the app keeps that layout and is scaled down uniformly -> UI is never cut off.
- While dragging, the content is stretched live and the real scene size is committed ~14x/second, then once more on release.
- Per-app opt-out (old "scale the whole screen" behaviour): add the bundle id with `false` to
  `/var/mobile/Library/Preferences/com.milkyway.reborn.scalemode.plist`.
  On iPad, apps that are not multitasking-capable automatically use the legacy mode.

# Tuning
All look/size constants are `#define`s at the top of `MWWindowView.m`
(`MW_TITLEBAR_H`, `MW_CORNER_RADIUS`, `MW_SHADOW_*`, `MW_MIN_WINDOW_*`, `MW_MIN_LOGICAL_*`, handle sizes) and `MWDock.m`.
The old theme plist (`com.milkyway.reborn.theme*.plist`) is no longer used for window geometry/colors.

# Credit
- Original MilkyWay2 tweak by akusio
- The fix on iOS 14 for references by brendonjkding
- with claude code and ida stuff
