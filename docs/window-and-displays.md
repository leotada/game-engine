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
// w.hdr.enabled, w.hdr.sdrWhiteLevel, w.hdr.headroom   HDR state of the output (see "HDR")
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
    // d.hdrEnabled     OS reports HDR headroom on this display (informational, see "HDR")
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

## HDR

`app.window.hdr()` (also `WindowInfo.hdr`) reads what the compositor reports for the window's output:

| Field | Meaning |
|:---|:---|
| `enabled` | The output has headroom above SDR white: an HDR display with HDR turned on in the OS. |
| `sdrWhiteLevel` | SDR white in linear sRGB / scRGB units, where 1.0 = 80 nits (2.5 = 200 nits). Always 1.0 for EDR on Apple. |
| `headroom` | How far above SDR white the output can go (4.0 = four times SDR white); 1.0 without HDR. |
| `peakLevel()` | `sdrWhiteLevel * headroom`: the brightest value the output shows, in the same units. |

`DisplayInfo.hdrEnabled` is the per-display flag. It is informational only: some platforms report HDR only per
window, so a false there can mean "unknown". Prefer the window value.

The values change when the player toggles HDR in the OS or moves the window to another monitor. SDL sends
`SDL_EVENT_WINDOW_HDR_STATE_CHANGED` and `SDL_EVENT_WINDOW_DISPLAY_CHANGED` (constants in `bindings.sdl3`); read
`hdr()` again when a settings screen opens rather than caching it for the whole session.

What a game can do with it today: show or hide an "HDR" option, pick a brighter UI or exposure, or tell the player
their screen supports HDR. **The engine's swapchain is SDR** (`bgra8Unorm`, tone-mapped); HDR output (a float
swapchain with an HDR color space) is not implemented, so `enabled` does not change what is rendered.

On Linux the result depends on the compositor's color-management support. KWin (Plasma 6) can report a small
headroom (for example 1.3) on SDR monitors when its brightness settings leave room above the reference white.
So `enabled` alone does not prove the panel is an HDR panel: check that `headroom` is large (2.0 or more) too.

## Platform notes

- **Wayland** does not expose window positions. `Window.position` returns what SDL requested (centered on the
  display unless the game set a position), not where the compositor put the window. Display bounds are reported.
- **Refresh rate** is 0 when the platform does not report it (SDL's dummy driver, some web browsers). Variable
  refresh rate monitors report their current nominal rate.
- **Web**: expect a single display and no exclusive fullscreen modes (`listFullscreenModes` may return 0).

## Not covered yet

- HDR swapchain output (float format + HDR color space), and the ICC profile (`SDL_GetWindowICCProfile`).

- Choosing an exclusive fullscreen mode (`SDL_SetWindowFullscreenMode`): `App.setFullscreen` uses borderless
  desktop fullscreen at the display's current mode.
- Display hot-plug events (`SDL_EVENT_DISPLAY_*`): re-query on demand instead.
- Moving the window to another display.
