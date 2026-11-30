# Window and Display Queries

How a game reads the state of its window and the monitors connected to the machine: sizes, refresh rates,
scale factors and supported fullscreen modes. For creating and changing the window (fullscreen, size, title,
cursor), see the `App` & `Window` section of the [game development guide](game-development-guide.md).

Everything on this page is `nothrow @nogc` and allocation-free, so it can run inside the frame loop. SDL's
video subsystem must be up, which `App.create` / `Window.create` already guarantee.

## Units: pixels vs window coordinates

SDL has two units, and they differ on HiDPI displays:

| Unit | Where it shows up | Example on a 2x display |
|:---|:---|:---|
| **Pixels** | `Window.width()/height()`, `WindowInfo.pixelWidth/pixelHeight`, the swapchain, render targets | 2560 × 1440 |
| **Window coordinates** | `Window.logicalSize`, `WindowInfo.width/height`, `App.setSize`, `DisplayMode.width/height`, `DisplayInfo.bounds` | 1280 × 720 |

`pixelDensity` is the ratio between the two. Rendering and UI layout use pixels; anything SDL positions
(window size requests, display bounds, modes) uses window coordinates. `DisplayMode.pixelWidth()/pixelHeight()`
convert a mode to pixels.

Without `WindowOptions.highPixelDensity`, the density stays 1.0 and the compositor upscales the window.

## Window state

```d
import engine.platform.window : WindowInfo;

WindowInfo w = app.window.info();
// w.pixelWidth, w.pixelHeight   drawable size (same as app.window.width/height)
// w.width, w.height             client size in window coordinates
// w.x, w.y                      position (see Wayland note)
// w.pixelDensity                pixels per window coordinate
// w.displayScale                pixelDensity × OS content scale — scale UI by this
// w.displayId, w.refreshRate    the monitor the window is mostly on, and its current Hz
// w.fullscreen, w.borderless, w.resizable, w.minimized, w.maximized, w.hidden
// w.inputFocus                  keyboard focus
// w.mouseFocus                  pointer over the window
```

`info()` makes one SDL call per field. When only one value is needed, use its getter: `logicalSize(out w, out h)`,
`position(out x, out y)`, `pixelDensity()`, `displayScale()`, `displayId()`, `display(out DisplayInfo)`,
`refreshRate()`, `isFullscreen()`, `isMinimized()`, `isMaximized()`, `isBorderless()`, `isResizable()`,
`isHidden()`, `hasInputFocus()`, `hasMouseFocus()`.

`width()/height()` are cached and only change in `App.handleResize` (or `setFullscreen` / `setSize`), so they always
match the swapchain. The other getters read SDL live.

Typical uses:

- Pause or stop rendering while `isMinimized()`; mute or pause on `!hasInputFocus()`.
- Cap the frame rate to the monitor: `app.setTargetFps(cast(uint) app.window.refreshRate())`. A rate of 0 means the
  platform did not report one; keep your default then.
- Scale UI text by `displayScale()`.

## Monitors

```d
import engine.platform.display;

DisplayInfo[MAX_DISPLAYS] displays;
immutable size_t n = listDisplays(displays[]);
foreach (ref d; displays[0 .. n]) {
    // d.id, d.name, d.primary
    // d.currentMode.width/height, d.refreshRate (Hz), d.currentMode.preciseRefreshRate (59.94 for 60000/1001)
    // d.desktopMode    the OS desktop mode (differs from currentMode while a game holds an exclusive mode)
    // d.bounds         area in global desktop coordinates (multi-monitor layout)
    // d.usableBounds   bounds minus taskbars / docks
    // d.contentScale   OS UI scale (1.25 for "125 %")
    // d.orientation    landscape / portrait (mobile)
}
```

| Function | Returns |
|:---|:---|
| `displayCount()` | Number of connected displays. |
| `primaryDisplayId()` | Id of the OS primary display (0 when unknown). |
| `displayIds(buf[])` | Fills ids; returns how many. |
| `listDisplays(buf[])` | Fills `DisplayInfo`; returns how many. The primary is not guaranteed to be first: check `primary`. |
| `queryDisplay(id, out info)` | One display; false for an unknown id. |
| `listFullscreenModes(id, buf[])` | Exclusive-fullscreen `DisplayMode`s, best first (largest, then highest refresh rate). |
| `Window.display(out info)` | The display the window is on. |

Display ids are stable while a monitor stays connected; a monitor unplugged and plugged back in may get a new id.
`MAX_DISPLAYS` (16) caps how many entries `listDisplays` reads.

`DisplayInfo` is POD (the name is an inline 96-byte buffer read through `name()`), so a game can keep the list in
engine storage and refresh it when needed — for example once per settings-menu open.

## Platform notes

- **Wayland** does not expose window positions. `Window.position` returns what SDL requested (centered on the
  display unless the game set a position), not where the compositor put the window. Display bounds are reported.
- **Refresh rate** is 0 when the platform does not report it (SDL's dummy driver, some web browsers). Variable
  refresh rate monitors report their current nominal rate.
- **Web**: expect a single display and no exclusive fullscreen modes (`listFullscreenModes` may return 0).

## Not covered yet

- Choosing an exclusive fullscreen mode (`SDL_SetWindowFullscreenMode`): `App.setFullscreen` uses borderless
  desktop fullscreen at the display's current mode.
- Display hot-plug events (`SDL_EVENT_DISPLAY_*`): re-query on demand instead.
- Moving the window to another display.
