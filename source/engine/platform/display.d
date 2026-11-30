/// Monitor (display) queries: connected displays, resolution, refresh rate, bounds, content scale
/// and the fullscreen modes each one supports.
///
/// Everything here is `nothrow @nogc` and allocation-free: callers pass the destination slices.
/// SDL's video subsystem must be initialized, which `Window.create` / `App.create` already do.
module engine.platform.display;

import bindings.sdl3;

@safe:

/// Upper bound on displays a fixed-size buffer needs (`DisplayInfo[MAX_DISPLAYS]`).
enum size_t MAX_DISPLAYS = 16;

/// A display mode: resolution in SDL coordinates plus refresh rate.
struct DisplayMode {
    uint width;                 /// Width in SDL coordinates.
    uint height;                /// Height in SDL coordinates.
    float pixelDensity = 1.0f;  /// Pixels per coordinate (2.0 on a 2x HiDPI mode).
    float refreshRate = 0.0f;   /// Hz; 0 when the platform does not report one.
    int refreshNumerator;       /// Exact rate numerator (e.g. 60000), 0 when unknown.
    int refreshDenominator;     /// Exact rate denominator (e.g. 1001).

    /// Physical pixel width (`width * pixelDensity`).
    uint pixelWidth() const nothrow @nogc { return cast(uint)(width * pixelDensity + 0.5f); }
    /// Physical pixel height (`height * pixelDensity`).
    uint pixelHeight() const nothrow @nogc { return cast(uint)(height * pixelDensity + 0.5f); }

    /// Refresh rate from the exact fraction when available (59.94 for 60000/1001), else `refreshRate`.
    double preciseRefreshRate() const nothrow @nogc {
        if (refreshNumerator > 0 && refreshDenominator > 0)
            return cast(double) refreshNumerator / refreshDenominator;
        return refreshRate;
    }
}

/// Physical orientation of a display (mostly meaningful on mobile).
enum DisplayOrientation : ubyte {
    unknown,
    landscape,
    landscapeFlipped,
    portrait,
    portraitFlipped,
}

/// A rectangle in the global desktop coordinate space (SDL coordinates).
struct DisplayRect {
    int x;
    int y;
    uint width;
    uint height;
}

/// Snapshot of one connected display. POD: safe to keep in engine storage.
struct DisplayInfo {
    uint id;                     /// SDL display id; stable while the display stays connected.
    bool primary;                /// True for the OS primary display.
    DisplayRect bounds;          /// Full area in desktop coordinates.
    DisplayRect usableBounds;    /// Area minus taskbars / docks / panels.
    float contentScale = 1.0f;   /// OS UI scale factor (1.25 for "125 %").
    DisplayOrientation orientation;
    /// True when the OS reports HDR headroom above SDR white on this display. Informational only:
    /// not every platform reports HDR per display, so false can mean "unknown". The authoritative
    /// value for rendering is `Window.hdrEnabled` (`WindowInfo.hdr`).
    bool hdrEnabled;
    DisplayMode desktopMode;     /// The desktop's mode (what the OS uses outside exclusive fullscreen).
    DisplayMode currentMode;     /// The mode in effect now (differs while a game holds an exclusive mode).

    private char[96] _name = 0;
    private ubyte _nameLen;

    /// Human-readable display name (e.g. "DELL U2720Q"); may be empty.
    const(char)[] name() const return nothrow @nogc { return _name[0 .. _nameLen]; }

    /// Shortcut for `currentMode.refreshRate`.
    float refreshRate() const nothrow @nogc { return currentMode.refreshRate; }
    /// Shortcut for `currentMode.width` (SDL coordinates).
    uint width() const nothrow @nogc { return currentMode.width; }
    /// Shortcut for `currentMode.height` (SDL coordinates).
    uint height() const nothrow @nogc { return currentMode.height; }

    package void setName(scope const(char)[] text) nothrow @nogc {
        immutable size_t n = text.length < _name.length ? text.length : _name.length;
        _name[] = 0;
        _name[0 .. n] = text[0 .. n];
        _nameLen = cast(ubyte) n;
    }
}

/// Number of displays connected right now (0 when SDL video is not initialized).
size_t displayCount() nothrow @nogc @trusted {
    int count = 0;
    auto ids = SDL_GetDisplays(&count);
    if (ids is null) return 0;
    SDL_free(ids);
    return count > 0 ? cast(size_t) count : 0;
}

/// Id of the OS primary display, or 0 when unavailable.
uint primaryDisplayId() nothrow @nogc @trusted {
    return SDL_GetPrimaryDisplay();
}

/// Fill `dst` with the connected displays (primary first is NOT guaranteed: check `primary`).
/// Returns how many entries were written (at most `dst.length`).
size_t listDisplays(scope DisplayInfo[] dst) nothrow @nogc {
    if (dst.length == 0) return 0;
    uint[MAX_DISPLAYS] ids;
    immutable size_t n = displayIds(ids[]);
    size_t written = 0;
    foreach (id; ids[0 .. n]) {
        if (written == dst.length) break;
        if (queryDisplay(id, dst[written])) ++written;
    }
    return written;
}

/// Read every field of display `id`. Returns false (and leaves `info` default) for an unknown id.
bool queryDisplay(uint id, out DisplayInfo info) nothrow @nogc @trusted {
    if (id == 0) return false;
    SDL_Rect r;
    if (!SDL_GetDisplayBounds(id, &r)) return false;

    info.id = id;
    info.primary = SDL_GetPrimaryDisplay() == id;
    info.bounds = toRect(r);
    info.usableBounds = SDL_GetDisplayUsableBounds(id, &r) ? toRect(r) : info.bounds;
    immutable float scale = SDL_GetDisplayContentScale(id);
    info.contentScale = scale > 0 ? scale : 1.0f;
    info.orientation = toOrientation(SDL_GetCurrentDisplayOrientation(id));
    immutable props = SDL_GetDisplayProperties(id);
    info.hdrEnabled = props != 0 && SDL_GetBooleanProperty(props, SDL_PROP_DISPLAY_HDR_ENABLED_BOOLEAN, false);
    info.desktopMode = toMode(SDL_GetDesktopDisplayMode(id));
    info.currentMode = toMode(SDL_GetCurrentDisplayMode(id));
    info.setName(cstrSlice(SDL_GetDisplayName(id)));
    return true;
}

/// Fill `dst` with the exclusive-fullscreen modes display `id` supports, best first
/// (largest, then highest refresh rate). Returns how many were written.
size_t listFullscreenModes(uint id, scope DisplayMode[] dst) nothrow @nogc @trusted {
    if (id == 0 || dst.length == 0) return 0;
    int count = 0;
    auto modes = SDL_GetFullscreenDisplayModes(id, &count);
    if (modes is null) return 0;
    scope(exit) SDL_free(modes);
    size_t written = 0;
    foreach (i; 0 .. count) {
        if (written == dst.length || modes[i] is null) break;
        dst[written++] = toMode(modes[i]);
    }
    return written;
}

/// Write up to `dst.length` connected display ids; returns how many were written.
size_t displayIds(scope uint[] dst) nothrow @nogc @trusted {
    int count = 0;
    auto ids = SDL_GetDisplays(&count);
    if (ids is null) return 0;
    scope(exit) SDL_free(ids);
    size_t n = 0;
    foreach (i; 0 .. count) {
        if (n == dst.length) break;
        dst[n++] = ids[i];
    }
    return n;
}

package DisplayMode toMode(scope const(SDL_DisplayMode)* m) nothrow @nogc @trusted {
    DisplayMode r;
    if (m is null) return r;
    r.width = m.w > 0 ? cast(uint) m.w : 0;
    r.height = m.h > 0 ? cast(uint) m.h : 0;
    r.pixelDensity = m.pixel_density > 0 ? m.pixel_density : 1.0f;
    r.refreshRate = m.refresh_rate > 0 ? m.refresh_rate : 0.0f;
    r.refreshNumerator = m.refresh_rate_numerator;
    r.refreshDenominator = m.refresh_rate_denominator;
    return r;
}

private DisplayRect toRect(SDL_Rect r) nothrow @nogc {
    return DisplayRect(r.x, r.y, r.w > 0 ? cast(uint) r.w : 0, r.h > 0 ? cast(uint) r.h : 0);
}

private DisplayOrientation toOrientation(SDL_DisplayOrientation o) nothrow @nogc {
    switch (o) {
        case SDL_DisplayOrientation.SDL_ORIENTATION_LANDSCAPE:         return DisplayOrientation.landscape;
        case SDL_DisplayOrientation.SDL_ORIENTATION_LANDSCAPE_FLIPPED: return DisplayOrientation.landscapeFlipped;
        case SDL_DisplayOrientation.SDL_ORIENTATION_PORTRAIT:          return DisplayOrientation.portrait;
        case SDL_DisplayOrientation.SDL_ORIENTATION_PORTRAIT_FLIPPED:  return DisplayOrientation.portraitFlipped;
        default:                                                       return DisplayOrientation.unknown;
    }
}

private const(char)[] cstrSlice(const(char)* s) nothrow @nogc @trusted {
    if (s is null) return null;
    size_t n = 0;
    while (s[n] != '\0') ++n;
    return s[0 .. n];
}

@("display: SDL mode conversion keeps resolution, density and exact refresh rate")
@trusted unittest {
    SDL_DisplayMode m;
    m.w = 1920; m.h = 1080; m.pixel_density = 2.0f;
    m.refresh_rate = 59.94f; m.refresh_rate_numerator = 60_000; m.refresh_rate_denominator = 1001;
    immutable d = toMode(&m);
    assert(d.width == 1920 && d.height == 1080);
    assert(d.pixelWidth == 3840 && d.pixelHeight == 2160);
    assert(d.preciseRefreshRate > 59.94 && d.preciseRefreshRate < 59.941);

    m.refresh_rate = 0; m.refresh_rate_numerator = 0; m.pixel_density = 0;
    immutable u = toMode(&m);
    assert(u.refreshRate == 0 && u.preciseRefreshRate == 0 && u.pixelDensity == 1.0f);
    assert(toMode(null) == DisplayMode.init);
}

@("display: name is truncated, not overflowed")
unittest {
    DisplayInfo info;
    char[200] longName = 'x';
    info.setName(longName[]);
    assert(info.name.length == 96);
    info.setName("Monitor");
    assert(info.name == "Monitor");
}

@("display: dummy video driver reports one display with a mode")
@trusted unittest {
    SDL_SetHint("SDL_VIDEO_DRIVER", "dummy");
    scope(exit) SDL_SetHint("SDL_VIDEO_DRIVER", null);
    if (!SDL_InitSubSystem(SDL_INIT_VIDEO)) return; // dummy driver not compiled in: nothing to check
    scope(exit) SDL_QuitSubSystem(SDL_INIT_VIDEO);

    assert(displayCount() >= 1);
    DisplayInfo[MAX_DISPLAYS] displays;
    immutable n = listDisplays(displays[]);
    assert(n == displayCount());
    assert(displays[0].id != 0);
    assert(displays[0].width > 0 && displays[0].height > 0);
    assert(displays[0].bounds.width > 0);

    DisplayInfo byId;
    assert(queryDisplay(displays[0].id, byId));
    assert(byId.currentMode == displays[0].currentMode);
    assert(!queryDisplay(0, byId));

    DisplayMode[8] modes;
    listFullscreenModes(displays[0].id, modes[]); // may be 0 on dummy; must not crash
}
