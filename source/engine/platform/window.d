/// SDL3 window wrapper with multiplatform surface handle extraction (Wayland, X11 fallback, Win32, Android, Metal).
module engine.platform.window;

import bindings.sdl3;
import engine.core.log;
import engine.platform.display;

@safe:

enum NativeSurfaceBackend : ubyte {
    none = 0,
    wayland = 1,
    x11 = 2,
    win32 = 3,
    android = 4,
    metal = 5,
    webCanvas = 6,
}

struct NativeSurfaceInfo {
    NativeSurfaceBackend backend = NativeSurfaceBackend.none;
    void* displayOrInstance = null; // wl_display*, Display* (X11), HINSTANCE (Win32)
    void* windowOrSurface   = null; // wl_surface*, HWND (Win32), ANativeWindow* (Android), CAMetalLayer* (Apple)
    ulong x11Window         = 0;    // Window ID (X11)
    const(char)* canvasSelector = null; // CSS selector (Emscripten WebGPU)
}

/// Options for `Window.create`.
struct WindowOptions {
    bool fullscreen = false;
    bool borderless = false;
    bool resizable = false;
    bool highPixelDensity = false;
    bool hidden = false;
}

/// HDR state of the window's output, as reported by the OS compositor (SDL window properties).
/// Re-read after `SDL_EVENT_WINDOW_HDR_STATE_CHANGED` / `SDL_EVENT_WINDOW_DISPLAY_CHANGED`.
struct WindowHdr {
    /// True when the output has headroom above SDR white (an HDR display with HDR turned on).
    bool enabled;
    /// SDR white in linear sRGB units (scRGB on Windows: 80 nits = 1.0, so 200 nits reads 2.5;
    /// always 1.0 for EDR on Apple). 1.0 when not reported.
    float sdrWhiteLevel = 1.0f;
    /// Extra range above SDR white the output can show (4.0 = four times SDR white). 1.0 without HDR.
    float headroom = 1.0f;

    /// Peak brightness the output can show, in multiples of 80 nits (scRGB units): `sdrWhiteLevel * headroom`.
    float peakLevel() const nothrow @nogc { return sdrWhiteLevel * headroom; }
}

/// Snapshot of the window's current state (see `Window.info`). POD.
struct WindowInfo {
    uint pixelWidth;            /// Drawable size in pixels (the swapchain size, same as `Window.width`).
    uint pixelHeight;           /// Drawable height in pixels (same as `Window.height`).
    uint width;                 /// Client size in SDL window coordinates (smaller than pixels on HiDPI).
    uint height;                /// Client height in SDL window coordinates.
    int x;                      /// Position in desktop coordinates; not the real one on Wayland (see `Window.position`).
    int y;
    float pixelDensity = 1.0f;  /// Pixels per window coordinate (`pixelWidth / width`).
    float displayScale = 1.0f;  /// Pixel density times the OS content scale: the UI scale to use.
    uint displayId;             /// Display the window is mostly on (0 when unknown).
    float refreshRate = 0.0f;   /// Hz of that display's current mode; 0 when not reported.
    WindowHdr hdr;              /// HDR state of the window's output.
    bool fullscreen;
    bool borderless;
    bool resizable;
    bool minimized;
    bool maximized;
    bool hidden;
    bool inputFocus;            /// Keyboard focus.
    bool mouseFocus;            /// Pointer is over the window.
}

struct Window {
    private SDL_Window* handle;
    private SDL_MetalView metalView;
    private SDL_Cursor* customCursor;
    private uint w, h;

    @disable this(this);

    static Window create(const(char)* title, uint width, uint height,
                         WindowOptions opts = WindowOptions.init) @trusted {
        // SDL captures the pointer on every button press and, on KWin/Wayland,
        // that capture does a wl_display round-trip. Nested with the wgpu
        // present wait, the round-trip stalls the frame for a few seconds.
        SDL_SetHint("SDL_MOUSE_AUTO_CAPTURE", "0");
        if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS | SDL_INIT_AUDIO | SDL_INIT_GAMEPAD)) {
            err("SDL_Init failed");
            assert(false);
        }
        ulong flags = 0;
        if (opts.fullscreen)       flags |= SDL_WINDOW_FULLSCREEN;
        if (opts.borderless)       flags |= SDL_WINDOW_BORDERLESS;
        if (opts.resizable)        flags |= SDL_WINDOW_RESIZABLE;
        if (opts.highPixelDensity) flags |= SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (opts.hidden)           flags |= SDL_WINDOW_HIDDEN;

        auto win = SDL_CreateWindow(title, width, height, flags);
        if (win is null) {
            err("SDL_CreateWindow failed");
            assert(false);
        }
        engine.core.log.info("Window created");

        SDL_MetalView mv = null;
        version (OSX) {
            mv = SDL_Metal_CreateView(win);
        } else version (iOS) {
            mv = SDL_Metal_CreateView(win);
        }

        Window result = Window(win, mv, null, width, height);
        result.refreshSize();
        return result;
    }

    bool valid() const nothrow @nogc { return handle !is null; }
    uint width()  const nothrow @nogc { return w; }
    uint height() const nothrow @nogc { return h; }

    /// Toggle exclusive/desktop fullscreen mode. Does NOT update width()/height():
    /// the size change is consumed by `refreshSize()`, and a caller that consumed it
    /// here would leave the swapchain at the old size. Prefer `App.setFullscreen`,
    /// which also reconfigures the swapchain and render targets.
    bool setFullscreen(bool enabled) @trusted {
        if (handle is null) return false;
        immutable bool ok = SDL_SetWindowFullscreen(handle, enabled);
        SDL_SyncWindow(handle);
        return ok;
    }

    /// Request a new windowed client size (SDL window coordinates; on high-DPI displays the
    /// drawable size in pixels can differ). Like `setFullscreen` it does NOT update
    /// width()/height(): that happens in `refreshSize()`. Prefer `App.setSize`, which also
    /// reconfigures the swapchain and render targets. Returns false for an invalid size,
    /// while fullscreen, or when SDL refuses the change.
    bool setSize(uint width, uint height) @trusted {
        if (handle is null || width == 0 || height == 0 || width > int.max || height > int.max) return false;
        if (isFullscreen()) return false;
        immutable bool ok = SDL_SetWindowSize(handle, cast(int) width, cast(int) height);
        SDL_SyncWindow(handle);
        return ok;
    }

    bool isFullscreen() const nothrow @nogc @trusted {
        if (handle is null) return false;
        return (SDL_GetWindowFlags(cast(SDL_Window*) handle) & SDL_WINDOW_FULLSCREEN) != 0;
    }

    private ulong flags() const nothrow @nogc @trusted {
        return handle is null ? 0 : SDL_GetWindowFlags(cast(SDL_Window*) handle);
    }

    bool isMinimized()  const nothrow @nogc { return (flags() & SDL_WINDOW_MINIMIZED) != 0; }
    bool isMaximized()  const nothrow @nogc { return (flags() & SDL_WINDOW_MAXIMIZED) != 0; }
    bool isBorderless() const nothrow @nogc { return (flags() & SDL_WINDOW_BORDERLESS) != 0; }
    bool isResizable()  const nothrow @nogc { return (flags() & SDL_WINDOW_RESIZABLE) != 0; }
    bool isHidden()     const nothrow @nogc { return (flags() & SDL_WINDOW_HIDDEN) != 0; }
    /// True while the window has keyboard focus.
    bool hasInputFocus() const nothrow @nogc { return (flags() & SDL_WINDOW_INPUT_FOCUS) != 0; }
    /// True while the pointer is over the window.
    bool hasMouseFocus() const nothrow @nogc { return (flags() & SDL_WINDOW_MOUSE_FOCUS) != 0; }

    /// Client size in SDL window coordinates, read live from SDL. On HiDPI it is smaller than the
    /// pixel size in `width()/height()`; window-coordinate APIs (`setSize`, mouse position) use it.
    bool logicalSize(out uint lw, out uint lh) const nothrow @nogc @trusted {
        if (handle is null) return false;
        int iw = 0, ih = 0;
        if (!SDL_GetWindowSize(cast(SDL_Window*) handle, &iw, &ih) || iw <= 0 || ih <= 0) return false;
        lw = cast(uint) iw;
        lh = cast(uint) ih;
        return true;
    }

    /// Position of the client area in desktop coordinates. Wayland does not expose window positions:
    /// there SDL reports the position it asked for (centered on the display by default), not the real one.
    bool position(out int px, out int py) const nothrow @nogc @trusted {
        if (handle is null) return false;
        int ix = 0, iy = 0;
        if (!SDL_GetWindowPosition(cast(SDL_Window*) handle, &ix, &iy)) return false;
        px = ix;
        py = iy;
        return true;
    }

    /// Pixels per window coordinate (2.0 on a 2x HiDPI window with `highPixelDensity`).
    float pixelDensity() const nothrow @nogc @trusted {
        if (handle is null) return 1.0f;
        immutable float d = SDL_GetWindowPixelDensity(cast(SDL_Window*) handle);
        return d > 0 ? d : 1.0f;
    }

    /// Pixel density times the display's content scale: the factor to scale UI by.
    float displayScale() const nothrow @nogc @trusted {
        if (handle is null) return 1.0f;
        immutable float s = SDL_GetWindowDisplayScale(cast(SDL_Window*) handle);
        return s > 0 ? s : 1.0f;
    }

    /// Id of the display the window is mostly on (0 when unknown). See `engine.platform.display`.
    uint displayId() const nothrow @nogc @trusted {
        return handle is null ? 0 : SDL_GetDisplayForWindow(cast(SDL_Window*) handle);
    }

    /// Full info on the display the window is on. Returns false when it cannot be determined.
    bool display(out DisplayInfo dst) const nothrow @nogc {
        return queryDisplay(displayId(), dst);
    }

    /// Refresh rate (Hz) of the current mode of the window's display; 0 when not reported.
    /// Handy for `App.setTargetFps(cast(uint) window.refreshRate)`.
    float refreshRate() const nothrow @nogc @trusted {
        immutable uint id = displayId();
        if (id == 0) return 0.0f;
        return toMode(SDL_GetCurrentDisplayMode(id)).refreshRate;
    }

    /// HDR state of the window's output (enabled, SDR white level, headroom). The engine's
    /// swapchain is SDR today; this tells a game whether the player's screen could show HDR.
    WindowHdr hdr() const nothrow @nogc @trusted {
        WindowHdr r;
        if (handle is null) return r;
        immutable props = SDL_GetWindowProperties(cast(SDL_Window*) handle);
        if (props == 0) return r;
        r.enabled = SDL_GetBooleanProperty(props, SDL_PROP_WINDOW_HDR_ENABLED_BOOLEAN, false);
        immutable float white = SDL_GetFloatProperty(props, SDL_PROP_WINDOW_SDR_WHITE_LEVEL_FLOAT, 1.0f);
        immutable float head = SDL_GetFloatProperty(props, SDL_PROP_WINDOW_HDR_HEADROOM_FLOAT, 1.0f);
        r.sdrWhiteLevel = white > 0 ? white : 1.0f;
        r.headroom = head >= 1.0f ? head : 1.0f;
        return r;
    }

    /// Shortcut for `hdr().enabled`.
    bool hdrEnabled() const nothrow @nogc { return hdr().enabled; }

    /// Snapshot of size, position, scale, display and state flags in one call.
    WindowInfo info() const nothrow @nogc {
        WindowInfo r;
        r.pixelWidth = w;
        r.pixelHeight = h;
        logicalSize(r.width, r.height);
        position(r.x, r.y);
        r.pixelDensity = pixelDensity();
        r.displayScale = displayScale();
        r.displayId = displayId();
        r.refreshRate = refreshRate();
        r.hdr = hdr();
        immutable ulong f = flags();
        r.fullscreen = (f & SDL_WINDOW_FULLSCREEN) != 0;
        r.borderless = (f & SDL_WINDOW_BORDERLESS) != 0;
        r.resizable  = (f & SDL_WINDOW_RESIZABLE) != 0;
        r.minimized  = (f & SDL_WINDOW_MINIMIZED) != 0;
        r.maximized  = (f & SDL_WINDOW_MAXIMIZED) != 0;
        r.hidden     = (f & SDL_WINDOW_HIDDEN) != 0;
        r.inputFocus = (f & SDL_WINDOW_INPUT_FOCUS) != 0;
        r.mouseFocus = (f & SDL_WINDOW_MOUSE_FOCUS) != 0;
        return r;
    }

    /// Update the window title bar text (UTF-8, truncated to 255 bytes).
    void setTitle(scope const(char)[] title) nothrow @nogc @trusted {
        if (handle is null) return;
        char[256] buf = 0;
        immutable size_t n = title.length < 255 ? title.length : 255;
        buf[0 .. n] = title[0 .. n];
        buf[n] = '\0';
        SDL_SetWindowTitle(handle, buf.ptr);
    }

    /// Set the OS window icon from an RGBA8 pixel buffer (top-left origin).
    bool setIcon(const(ubyte)[] rgba, uint iconW, uint iconH) nothrow @nogc @trusted {
        if (handle is null || iconW == 0 || iconH == 0) return false;
        if (rgba.length < cast(size_t) iconW * iconH * 4) return false;
        auto surf = SDL_CreateSurfaceFrom(
            cast(int) iconW, cast(int) iconH,
            SDL_PIXELFORMAT_RGBA32,
            cast(void*) rgba.ptr,
            cast(int)(iconW * 4)
        );
        if (surf is null) return false;
        scope(exit) SDL_DestroySurface(surf);
        return SDL_SetWindowIcon(handle, surf);
    }

    bool setResizable(bool enabled) nothrow @nogc @trusted {
        return handle !is null && SDL_SetWindowResizable(handle, enabled);
    }

    bool setBordered(bool enabled) nothrow @nogc @trusted {
        return handle !is null && SDL_SetWindowBordered(handle, enabled);
    }

    /// Show or hide the OS mouse cursor.
    bool setCursorVisible(bool visible) nothrow @nogc @trusted {
        return visible ? SDL_ShowCursor() : SDL_HideCursor();
    }

    bool isCursorVisible() const nothrow @nogc @trusted {
        return SDL_CursorVisible();
    }

    /// Set an RGBA8 custom image as the active OS mouse cursor.
    bool setCustomCursor(const(ubyte)[] rgba, uint cursorW, uint cursorH,
                         int hotX = 0, int hotY = 0) nothrow @nogc @trusted {
        if (cursorW == 0 || cursorH == 0) return false;
        if (rgba.length < cast(size_t) cursorW * cursorH * 4) return false;

        auto surf = SDL_CreateSurfaceFrom(
            cast(int) cursorW, cast(int) cursorH,
            SDL_PIXELFORMAT_RGBA32,
            cast(void*) rgba.ptr,
            cast(int)(cursorW * 4)
        );
        if (surf is null) return false;
        scope(exit) SDL_DestroySurface(surf);

        auto cursor = SDL_CreateColorCursor(surf, hotX, hotY);
        if (cursor is null) return false;

        if (!SDL_SetCursor(cursor)) {
            SDL_DestroyCursor(cursor);
            return false;
        }
        if (customCursor !is null) {
            SDL_DestroyCursor(customCursor);
        }
        customCursor = cursor;
        return true;
    }

    /// Restore the OS default cursor and free any custom cursor image.
    bool resetCursor() nothrow @nogc @trusted {
        immutable bool ok = SDL_SetCursor(null);
        if (customCursor !is null) {
            SDL_DestroyCursor(customCursor);
            customCursor = null;
        }
        return ok;
    }

    /// Re-read the drawable size (in pixels) from SDL. Returns true when it changed.
    bool refreshSize() @trusted {
        int pw = 0, ph = 0;
        if (!SDL_GetWindowSizeInPixels(handle, &pw, &ph) || pw <= 0 || ph <= 0) return false;
        if (cast(uint) pw == w && cast(uint) ph == h) return false;
        w = cast(uint) pw;
        h = cast(uint) ph;
        return true;
    }

    /// Lock the cursor to the window and switch to relative-motion mode
    /// (useful for FPS-style camera controllers). Pass `false` to release.
    bool setRelativeMouseMode(bool enabled) @trusted {
        return SDL_SetWindowRelativeMouseMode(handle, enabled);
    }

    /// Multiplatform surface info (Wayland with automatic X11 fallback on Linux, Win32, Android, Metal).
    NativeSurfaceInfo nativeSurface() @trusted {
        if (handle is null) return NativeSurfaceInfo.init;
        auto props = SDL_GetWindowProperties(handle);

        version (WebAssembly) {
            return NativeSurfaceInfo(NativeSurfaceBackend.webCanvas, null, null, 0, "#canvas".ptr);
        } else version (Windows) {
            void* hwnd = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WIN32_HWND_POINTER, null);
            void* hinst = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WIN32_HINSTANCE_POINTER, null);
            return NativeSurfaceInfo(NativeSurfaceBackend.win32, hinst, hwnd, 0);
        } else version (Android) {
            void* aWin = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, null);
            return NativeSurfaceInfo(NativeSurfaceBackend.android, null, aWin, 0);
        } else version (OSX) {
            void* layer = metalView !is null ? SDL_Metal_GetLayer(metalView) : null;
            return NativeSurfaceInfo(NativeSurfaceBackend.metal, null, layer, 0);
        } else version (iOS) {
            void* layer = metalView !is null ? SDL_Metal_GetLayer(metalView) : null;
            return NativeSurfaceInfo(NativeSurfaceBackend.metal, null, layer, 0);
        } else {
            // Linux / Unix: Primary = Wayland
            void* wlDisp = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, null);
            void* wlSurf = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, null);
            if (wlDisp !is null && wlSurf !is null) {
                return NativeSurfaceInfo(NativeSurfaceBackend.wayland, wlDisp, wlSurf, 0);
            }

            // Fallback: X11 (useful when running the standalone game on X11 or XWayland)
            void* x11Disp = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_X11_DISPLAY_POINTER, null);
            long x11Win = SDL_GetNumberProperty(props, SDL_PROP_WINDOW_X11_WINDOW_NUMBER, 0);
            if (x11Disp !is null && x11Win != 0) {
                engine.core.log.info("Native surface: falling back to X11");
                return NativeSurfaceInfo(NativeSurfaceBackend.x11, x11Disp, null, cast(ulong) x11Win);
            }

            warn("Unable to extract Wayland or X11 native surface handles from SDL window");
            return NativeSurfaceInfo.init;
        }
    }

    /// Get Wayland wl_display pointer (for WGPU surface creation). Kept for backward compatibility.
    void* waylandDisplay() @trusted {
        auto props = SDL_GetWindowProperties(handle);
        return SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, null);
    }

    /// Get Wayland wl_surface pointer (for WGPU surface creation). Kept for backward compatibility.
    void* waylandSurface() @trusted {
        auto props = SDL_GetWindowProperties(handle);
        return SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, null);
    }

    void destroy() @trusted {
        if (customCursor !is null) {
            SDL_SetCursor(null);
            SDL_DestroyCursor(customCursor);
            customCursor = null;
        }
        if (metalView !is null) {
            SDL_Metal_DestroyView(metalView);
            metalView = null;
        }
        if (handle !is null) {
            SDL_DestroyWindow(handle);
            handle = null;
            SDL_Quit();
            engine.core.log.info("Window destroyed");
        }
    }

    ~this() @trusted { destroy(); }
}
