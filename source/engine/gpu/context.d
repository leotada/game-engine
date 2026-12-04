/// GPU context — manages the WGPU instance→adapter→device→surface lifecycle.
/// Wayland-native surface creation for Linux.
module engine.gpu.context;

import bindings.wgpu;
import engine.core.pod : isPod;
import engine.platform.window : NativeSurfaceInfo, NativeSurfaceBackend;
import engine.core.log;

version (Windows) {
    private extern (C) void wgpuLogToStderr(uint level, WGPUStringView msg, void*) nothrow @nogc {
        import core.stdc.stdio : fprintf, stderr;
        fprintf(stderr, "[wgpu:%u] %.*s\n", level, cast(int) msg.length, msg.data);
    }

    private void enableWgpuLogFromEnv() nothrow @nogc @trusted {
        import core.stdc.stdlib : atoi, getenv;
        if (const(char)* lv = getenv("WGPU_LOG")) {
            wgpuSetLogCallback(&wgpuLogToStderr, null);
            wgpuSetLogLevel(cast(uint) atoi(lv));
        }
    }
}

@safe:

/// POD snapshot of the active GPU adapter (zero GC, fixed buffers).
struct AdapterInfo {
    char[128] deviceName = 0;
    ubyte deviceLen = 0;
    char[64] vendorName = 0;
    ubyte vendorLen = 0;
    WGPUBackendType backend = WGPUBackendType.undefined;
    WGPUAdapterType adapterType = WGPUAdapterType.unknown;
    uint vendorId = 0;
    uint deviceId = 0;

    const(char)[] device() const return pure nothrow @nogc { return deviceName[0 .. deviceLen]; }
    const(char)[] vendor() const return pure nothrow @nogc { return vendorName[0 .. vendorLen]; }

    const(char)[] backendName() const pure nothrow @nogc {
        final switch (backend) {
            case WGPUBackendType.d3d12:     return "DirectX 12";
            case WGPUBackendType.d3d11:     return "DirectX 11";
            case WGPUBackendType.vulkan:    return "Vulkan";
            case WGPUBackendType.openGL:    return "OpenGL";
            case WGPUBackendType.openGLES:  return "OpenGL ES";
            case WGPUBackendType.metal:     return "Metal";
            case WGPUBackendType.webGPU:    return "WebGPU";
            case WGPUBackendType.null_:     return "Null";
            case WGPUBackendType.undefined: return "Unknown";
        }
    }

    bool isIntegrated() const pure nothrow @nogc {
        return adapterType == WGPUAdapterType.integratedGPU;
    }

    bool isSoftware() const pure nothrow @nogc {
        return adapterType == WGPUAdapterType.cpu;
    }

    package void setDevice(scope const(char)[] s) pure nothrow @nogc {
        immutable n = s.length < deviceName.length ? s.length : deviceName.length;
        deviceName[] = 0;
        deviceName[0 .. n] = s[0 .. n];
        deviceLen = cast(ubyte) n;
    }

    package void setVendor(scope const(char)[] s) pure nothrow @nogc {
        immutable n = s.length < vendorName.length ? s.length : vendorName.length;
        vendorName[] = 0;
        vendorName[0 .. n] = s[0 .. n];
        vendorLen = cast(ubyte) n;
    }
}
static assert(isPod!AdapterInfo);

/// Build the ordered list of WGPU backends to try when requesting an adapter.
/// On native Windows, prefers DirectX 12 -> OpenGL -> Vulkan to avoid broken
/// pre-Skylake Intel Vulkan drivers; under Wine, prefers Vulkan first.
size_t backendFallbackOrder(WGPUBackendType requested, bool isWindows, bool isWine,
                            ref WGPUBackendType[4] outOrder) pure nothrow @nogc {
    size_t n = 0;
    void push(WGPUBackendType b) {
        foreach (i; 0 .. n)
            if (outOrder[i] == b) return;
        if (n < outOrder.length)
            outOrder[n++] = b;
    }
    if (requested != WGPUBackendType.undefined)
        push(requested);
    if (isWindows) {
        if (isWine) {
            push(WGPUBackendType.vulkan);
            push(WGPUBackendType.d3d12);
            push(WGPUBackendType.openGL);
            push(WGPUBackendType.undefined);
        } else {
            push(WGPUBackendType.d3d12);
            push(WGPUBackendType.openGL);
            push(WGPUBackendType.vulkan);
            push(WGPUBackendType.undefined);
        }
    } else {
        push(WGPUBackendType.undefined);
    }
    return n;
}

private WGPUBackendType parseBackendEnv() nothrow @nogc @trusted {
    import core.stdc.stdlib : getenv;
    import core.stdc.string : strcmp;
    const(char)* be = getenv("WGPU_BACKEND");
    if (be is null || be[0] == '\0')
        return WGPUBackendType.undefined;
    if (strcmp(be, "vulkan") == 0 || strcmp(be, "vk") == 0)
        return WGPUBackendType.vulkan;
    if (strcmp(be, "dx12") == 0 || strcmp(be, "d3d12") == 0)
        return WGPUBackendType.d3d12;
    if (strcmp(be, "gl") == 0 || strcmp(be, "opengl") == 0)
        return WGPUBackendType.openGL;
    return WGPUBackendType.undefined;
}

struct GpuContext {
    private WGPUInstance  instance;
    private WGPUAdapter   adapter;
    private WGPUDevice    device;
    private WGPUQueue     queue;
    private WGPUSurface   surface;
    private WGPUTextureFormat surfaceFormat;
    private WGPUPresentMode presentModeVal;
    private uint surfW, surfH;
    private bool timestamps; /// device created with timestamp-query features (GPU profiler)
    private AdapterInfo info_;

    @disable this(this);

    /// Initialize the full WGPU stack with a multiplatform native surface.
    static void create(ref GpuContext ctx, NativeSurfaceInfo surfInfo,
                       uint width, uint height,
                       WGPUPresentMode presentMode = WGPUPresentMode.fifo) @trusted {

        // 1. Instance
        version (Windows) enableWgpuLogFromEnv();
        WGPUInstanceDescriptor instDesc;
        ctx.instance = wgpuCreateInstance(&instDesc);
        if (ctx.instance is null) {
            fatal("wgpuCreateInstance failed");
        }
        version (WebAssembly) wgpuWebInstance = ctx.instance;
        info("WGPU instance created");

        // 2. Surface (Wayland / X11 fallback / Win32 / Android / Metal / WebGPU canvas)
        WGPUSurfaceSourceWaylandSurface waylandSource;
        WGPUSurfaceSourceXlibWindow x11Source;
        WGPUSurfaceSourceWindowsHWND win32Source;
        WGPUSurfaceSourceAndroidNativeWindow androidSource;
        WGPUSurfaceSourceMetalLayer metalSource;
        WGPUSurfaceSourceCanvasHTMLSelector webCanvasSource;
        WGPUChainedStruct* chainPtr = null;

        final switch (surfInfo.backend) {
            case NativeSurfaceBackend.wayland:
                waylandSource.chain.sType = WGPUSType.surfaceSourceWaylandSurface;
                waylandSource.chain.next  = null;
                waylandSource.display     = surfInfo.displayOrInstance;
                waylandSource.surface     = surfInfo.windowOrSurface;
                chainPtr = cast(WGPUChainedStruct*) &waylandSource;
                break;
            case NativeSurfaceBackend.x11:
                x11Source.chain.sType = WGPUSType.surfaceSourceXlibWindow;
                x11Source.chain.next  = null;
                x11Source.display     = surfInfo.displayOrInstance;
                x11Source.window      = surfInfo.x11Window;
                chainPtr = cast(WGPUChainedStruct*) &x11Source;
                break;
            case NativeSurfaceBackend.win32:
                win32Source.chain.sType = WGPUSType.surfaceSourceWindowsHWND;
                win32Source.chain.next  = null;
                win32Source.hinstance   = surfInfo.displayOrInstance;
                win32Source.hwnd        = surfInfo.windowOrSurface;
                chainPtr = cast(WGPUChainedStruct*) &win32Source;
                break;
            case NativeSurfaceBackend.android:
                androidSource.chain.sType = WGPUSType.surfaceSourceAndroidNativeWindow;
                androidSource.chain.next  = null;
                androidSource.window      = surfInfo.windowOrSurface;
                chainPtr = cast(WGPUChainedStruct*) &androidSource;
                break;
            case NativeSurfaceBackend.metal:
                metalSource.chain.sType = WGPUSType.surfaceSourceMetalLayer;
                metalSource.chain.next  = null;
                metalSource.layer       = surfInfo.windowOrSurface;
                chainPtr = cast(WGPUChainedStruct*) &metalSource;
                break;
            case NativeSurfaceBackend.webCanvas:
                webCanvasSource.chain.sType = WGPUSType.surfaceSourceCanvasHTMLSelector;
                webCanvasSource.chain.next  = null;
                webCanvasSource.selector    = wgpuStringView(
                    surfInfo.canvasSelector !is null ? surfInfo.canvasSelector : "#canvas"
                );
                chainPtr = cast(WGPUChainedStruct*) &webCanvasSource;
                break;
            case NativeSurfaceBackend.none:
                fatal("Cannot create WGPU surface: no native surface provided");
                break;
        }

        WGPUSurfaceDescriptor surfDesc;
        surfDesc.nextInChain = chainPtr;
        ctx.surface = wgpuInstanceCreateSurface(ctx.instance, &surfDesc);
        if (ctx.surface is null) {
            fatal("wgpuInstanceCreateSurface failed");
        }
        info("WGPU surface created (backend=", cast(int) surfInfo.backend, ")");

        initAdapterAndDevice(ctx, ctx.surface);

        // 6. Negotiate surface format and present mode dynamically
        WGPUTextureFormat chosenFormat = WGPUTextureFormat.bgra8Unorm;
        WGPUPresentMode chosenPresent = presentMode;

        WGPUSurfaceCapabilities caps;
        if (wgpuSurfaceGetCapabilities(ctx.surface, ctx.adapter, &caps) == WGPUStatus.success) {
            scope (exit) wgpuSurfaceCapabilitiesFreeMembers(caps);

            bool hasBgra = false;
            bool hasRgba = false;
            foreach (i; 0 .. caps.formatCount) {
                if (caps.formats[i] == WGPUTextureFormat.bgra8Unorm) hasBgra = true;
                if (caps.formats[i] == WGPUTextureFormat.rgba8Unorm) hasRgba = true;
            }

            if (hasBgra) {
                chosenFormat = WGPUTextureFormat.bgra8Unorm;
            } else if (hasRgba) {
                chosenFormat = WGPUTextureFormat.rgba8Unorm;
            } else if (caps.formatCount > 0) {
                chosenFormat = caps.formats[0];
            }

            bool presentSupported = false;
            foreach (i; 0 .. caps.presentModeCount) {
                if (caps.presentModes[i] == presentMode) {
                    presentSupported = true;
                    break;
                }
            }
            if (!presentSupported && caps.presentModeCount > 0) {
                chosenPresent = WGPUPresentMode.fifo;
            }
        }

        // Canvases only present with vsync.
        version (WebAssembly) chosenPresent = WGPUPresentMode.fifo;

        ctx.surfaceFormat = chosenFormat;
        ctx.presentModeVal = chosenPresent;
        ctx.surfW = width;
        ctx.surfH = height;
        ctx.configureSurface();

        info("GPU context fully initialized (format=", cast(uint) ctx.surfaceFormat, ")");
    }

    /// Legacy overload for Wayland display + surface pointers.
    static void create(ref GpuContext ctx, void* wlDisplay, void* wlSurface,
                       uint width, uint height,
                       WGPUPresentMode presentMode = WGPUPresentMode.fifo) @trusted {
        import engine.platform.window : NativeSurfaceInfo, NativeSurfaceBackend;
        NativeSurfaceInfo info;
        info.backend = NativeSurfaceBackend.wayland;
        info.displayOrInstance = wlDisplay;
        info.windowOrSurface   = wlSurface;
        create(ctx, info, width, height, presentMode);
    }

    /// Initialize a headless WGPU stack without an OS surface or window.
    static void createHeadless(ref GpuContext ctx, uint width, uint height,
                               WGPUTextureFormat format = WGPUTextureFormat.rgba8Unorm) @trusted {
        version (Windows) enableWgpuLogFromEnv();
        WGPUInstanceDescriptor instDesc;
        ctx.instance = wgpuCreateInstance(&instDesc);
        if (ctx.instance is null) {
            fatal("wgpuCreateInstance failed");
        }
        version (WebAssembly) wgpuWebInstance = ctx.instance;
        info("WGPU instance created (headless)");

        ctx.surface = null;
        initAdapterAndDevice(ctx, null);

        ctx.surfaceFormat = format;
        ctx.presentModeVal = WGPUPresentMode.fifo;
        ctx.surfW = width;
        ctx.surfH = height;
        info("Headless GPU context initialized (", width, "x", height, ", format=", cast(uint) format, ")");
    }

    private static WGPUAdapter tryRequestAdapter(WGPUInstance inst, WGPUSurface compatibleSurface,
                                                 WGPUBackendType backendType) @trusted {
        WGPURequestAdapterOptions adapterOpts;
        adapterOpts.compatibleSurface  = compatibleSurface;
        adapterOpts.powerPreference    = WGPUPowerPreference.highPerformance;
        adapterOpts.backendType        = backendType;

        WGPUAdapter result = null;
        WGPURequestAdapterCallbackInfo adapterCb;
        adapterCb.mode      = WGPUCallbackMode.allowProcessEvents;
        adapterCb.callback  = &onAdapterReady;
        adapterCb.userdata1 = cast(void*) &result;

        version (WebAssembly) {
            AsyncRequest!WGPUAdapter adapterReq;
            adapterCb.callback  = &onWebRequest!(WGPURequestAdapterStatus, WGPUAdapter);
            adapterCb.userdata1 = cast(void*) &adapterReq;
            wgpuInstanceRequestAdapter(inst, &adapterOpts, adapterCb);
            while (!adapterReq.done) {
                emscripten_sleep(1);
                wgpuInstanceProcessEvents(inst);
            }
            result = adapterReq.handle;
        } else {
            wgpuInstanceRequestAdapter(inst, &adapterOpts, adapterCb);
            wgpuInstanceProcessEvents(inst);
        }
        return result;
    }

    private static AdapterInfo queryAdapterInfo(WGPUAdapter adapter) @trusted {
        AdapterInfo res;
        WGPUAdapterInfo raw;
        if (wgpuAdapterGetInfo(adapter, &raw) != WGPUStatus.success)
            return res;
        scope (exit) wgpuAdapterInfoFreeMembers(raw);
        static const(char)[] viewSlice(WGPUStringView sv) nothrow @nogc {
            import core.stdc.string : strlen;
            if (sv.data is null) return null;
            immutable len = sv.length == WGPU_STRLEN ? strlen(sv.data) : sv.length;
            return sv.data[0 .. len];
        }
        auto dev = viewSlice(raw.device);
        if (dev.length == 0)
            dev = viewSlice(raw.description);
        res.setDevice(dev);
        res.setVendor(viewSlice(raw.vendor));
        res.backend = raw.backendType;
        res.adapterType = raw.adapterType;
        res.vendorId = raw.vendorID;
        res.deviceId = raw.deviceID;
        return res;
    }

    private static void initAdapterAndDevice(ref GpuContext ctx, WGPUSurface compatibleSurface) @trusted {
        bool isWindows = false;
        bool isWine = false;
        version (Windows) {
            isWindows = true;
            import core.sys.windows.winbase : GetModuleHandleA, GetProcAddress;
            auto nt = GetModuleHandleA("ntdll.dll");
            isWine = nt !is null && GetProcAddress(nt, "wine_get_version") !is null;
        }
        immutable requested = parseBackendEnv();
        WGPUBackendType[4] order;
        immutable orderCount = backendFallbackOrder(requested, isWindows, isWine, order);

        foreach (i; 0 .. orderCount) {
            ctx.adapter = tryRequestAdapter(ctx.instance, compatibleSurface, order[i]);
            if (ctx.adapter !is null) {
                if (i > 0)
                    warn("WGPU adapter fallback succeeded with backend ", cast(uint) order[i]);
                break;
            }
            if (i + 1 < orderCount)
                warn("WGPU adapter unavailable for backend ", cast(uint) order[i], ", trying fallback");
        }

        if (ctx.adapter is null) {
            fatal("Failed to obtain WGPU adapter");
        }
        ctx.info_ = queryAdapterInfo(ctx.adapter);
        info("WGPU adapter: ", ctx.info_.device(), " (", ctx.info_.backendName(),
             ", type=", cast(uint) ctx.info_.adapterType, ")");

        // Device (request raised limits for OpenPBR layer maps & Clustered Forward compute)
        WGPULimits adapterLimits;
        adapterLimits.nextInChain = null;
        WGPULimits reqLimits;
        reqLimits.nextInChain = null;
        WGPUDeviceDescriptor devDesc;
        if (wgpuAdapterGetLimits(ctx.adapter, &adapterLimits) == WGPUStatus.success) {
            static uint clampLimit(uint adapterVal, uint desired) pure nothrow @nogc {
                if (adapterVal == 0 || adapterVal == WGPU_LIMIT_U32_UNDEFINED) return desired;
                return adapterVal >= desired ? desired : adapterVal;
            }
            reqLimits.maxSampledTexturesPerShaderStage = clampLimit(adapterLimits.maxSampledTexturesPerShaderStage, 32);
            reqLimits.maxStorageBuffersPerShaderStage  = clampLimit(adapterLimits.maxStorageBuffersPerShaderStage, 8);
            reqLimits.maxComputeWorkgroupStorageSize   = clampLimit(adapterLimits.maxComputeWorkgroupStorageSize, 16384);
            reqLimits.maxComputeInvocationsPerWorkgroup = clampLimit(adapterLimits.maxComputeInvocationsPerWorkgroup, 64);
            reqLimits.maxComputeWorkgroupsPerDimension = clampLimit(adapterLimits.maxComputeWorkgroupsPerDimension, 65_535);
            devDesc.requiredLimits = &reqLimits;
        }
        // Optional features: requested only when the adapter has them, so the device never fails to
        // open because of one. Query them with `hasFeature`.
        WGPUFeatureName[6] features;
        size_t featureCount = 0;
        foreach (f; [WGPUFeatureName.textureCompressionBC, WGPUFeatureName.indirectFirstInstance,
                   WGPUFeatureName.multiDrawIndirectCount])
            if (wgpuAdapterHasFeature(ctx.adapter, f) != 0) features[featureCount++] = f;

        // GPU timestamps for the profiler (engine.gpu.gpu_profiler): only when the adapter has
        // all three features; `ENGINE_NO_GPU_TIMESTAMPS=1` opts out (fallback testing).
        WGPUFeatureName[3] tsFeatures = [WGPUFeatureName.timestampQuery,
            WGPUFeatureName.timestampQueryInsideEncoders, WGPUFeatureName.timestampQueryInsidePasses];
        version (WebAssembly) {} else {
            import core.stdc.stdlib : getenv;
            const optOut = getenv("ENGINE_NO_GPU_TIMESTAMPS");
            bool all = optOut is null || optOut[0] == '0';
            foreach (f; tsFeatures)
                all = all && wgpuAdapterHasFeature(ctx.adapter, f) != 0;
            if (all)
                foreach (f; tsFeatures) features[featureCount++] = f;
        }
        if (featureCount > 0) {
            devDesc.requiredFeatureCount = featureCount;
            devDesc.requiredFeatures = cast(void*) features.ptr;
        }
        WGPURequestDeviceCallbackInfo devCb;
        devCb.mode      = WGPUCallbackMode.allowProcessEvents;
        devCb.callback  = &onDeviceReady;
        devCb.userdata1 = cast(void*) &ctx.device;

        version (WebAssembly) {
            AsyncRequest!WGPUDevice deviceReq;
            devCb.callback  = &onWebRequest!(WGPURequestDeviceStatus, WGPUDevice);
            devCb.userdata1 = cast(void*) &deviceReq;
            wgpuAdapterRequestDevice(ctx.adapter, &devDesc, devCb);
            while (!deviceReq.done) {
                emscripten_sleep(1);
                wgpuInstanceProcessEvents(ctx.instance);
            }
            ctx.device = deviceReq.handle;
        } else {
            wgpuAdapterRequestDevice(ctx.adapter, &devDesc, devCb);
            wgpuInstanceProcessEvents(ctx.instance);
        }

        if (ctx.device is null) {
            fatal("Failed to obtain WGPU device");
        }
        info("WGPU device obtained");
        version (WebAssembly) {} else {
            ctx.timestamps = wgpuDeviceHasFeature(ctx.device, WGPUFeatureName.timestampQuery) != 0
                && wgpuDeviceHasFeature(ctx.device, WGPUFeatureName.timestampQueryInsidePasses) != 0;
        }
        info("GPU timestamps: ", ctx.timestamps ? "available" : "unavailable");

        // Queue
        ctx.queue = wgpuDeviceGetQueue(ctx.device);
    }

    private void configureSurface() @trusted {
        WGPUSurfaceConfiguration config;
        config.device      = device;
        config.format      = surfaceFormat;
        config.usage       = WGPUTextureUsage.renderAttachment | WGPUTextureUsage.copySrc; // copySrc: frame capture
        config.width       = surfW;
        config.height      = surfH;
        config.presentMode = presentModeVal;
        config.alphaMode   = WGPUCompositeAlphaMode.opaque;
        wgpuSurfaceConfigure(surface, &config);
    }

    void resize(uint w, uint h) @trusted {
        surfW = w;
        surfH = h;
        if (surface !is null)
            configureSurface();
    }

    /// Reconfigure swapchain present mode at runtime (`fifo` = vsync, `immediate`/`mailbox` = uncapped).
    /// Returns false if the adapter surface does not support the requested mode.
    bool setPresentMode(WGPUPresentMode mode) @trusted {
        if (surface is null || adapter is null || device is null) return false;
        WGPUSurfaceCapabilities caps;
        if (wgpuSurfaceGetCapabilities(surface, adapter, &caps) != WGPUStatus.success) {
            return false;
        }
        scope(exit) wgpuSurfaceCapabilitiesFreeMembers(caps);

        bool supported = false;
        if (caps.presentModes !is null) {
            foreach (i; 0 .. caps.presentModeCount) {
                if (caps.presentModes[i] == mode) {
                    supported = true;
                    break;
                }
            }
        }
        if (!supported) {
            return false;
        }
        if (presentModeVal != mode) {
            presentModeVal = mode;
            configureSurface();
        }
        return true;
    }

    WGPUPresentMode presentMode() const nothrow @nogc { return presentModeVal; }

    WGPUInstance getInstance() nothrow @nogc { return instance; }
    WGPUDevice   getDevice()  nothrow @nogc { return device; }
    WGPUQueue    getQueue()   nothrow @nogc { return queue; }
    ref const(AdapterInfo) adapterInfo() const return nothrow @nogc { return info_; }
    bool         isHeadless() const nothrow @nogc { return surface is null; }
    /// True when GPU timestamp queries (between and inside passes) are enabled on the device.
    bool timestampsSupported() const nothrow @nogc { return timestamps; }
    /// True when the device was opened with the optional feature `f`.
    bool hasFeature(WGPUFeatureName f) nothrow @nogc @trusted {
        return device !is null && wgpuDeviceHasFeature(device, f) != 0;
    }
    WGPUSurface  getSurface() nothrow @nogc { return surface; }
    WGPUTextureFormat getFormat() const nothrow @nogc { return surfaceFormat; }
    uint width()  const nothrow @nogc { return surfW; }
    uint height() const nothrow @nogc { return surfH; }

    void destroy() @trusted {
        if (instance is null && device is null) return;
        if (surface !is null)  { wgpuSurfaceUnconfigure(surface); wgpuSurfaceRelease(surface); surface = null; }
        if (queue !is null)    { wgpuQueueRelease(queue); queue = null; }
        if (device !is null)   { wgpuDeviceDestroy(device); wgpuDeviceRelease(device); device = null; }
        if (adapter !is null)  { wgpuAdapterRelease(adapter); adapter = null; }
        if (instance !is null) { wgpuInstanceRelease(instance); instance = null; }
        info("GPU context destroyed");
    }

    ~this() @trusted { destroy(); }
}

// ---------------------------------------------------------------------------
// Callbacks (extern(C) for WGPU)
// ---------------------------------------------------------------------------
version (WebAssembly) {
    /// Browser requests resolve after control returns to the event loop, with success or failure.
    private struct AsyncRequest(H) {
        H handle;
        bool done;
    }

    private extern (C) void onWebRequest(Status, H)(
        Status status, H handle, WGPUStringView message, void* userdata1, void* userdata2,
    ) nothrow @nogc @trusted {
        auto req = cast(AsyncRequest!H*) userdata1;
        if (status == Status.success) req.handle = handle;
        req.done = true;
    }
}

private extern(C) void onAdapterReady(
    WGPURequestAdapterStatus status,
    WGPUAdapter adapter,
    WGPUStringView message,
    void* userdata1,
    void* userdata2,
) nothrow @nogc @trusted {
    if (status == WGPURequestAdapterStatus.success) {
        *cast(WGPUAdapter*) userdata1 = adapter;
    }
}

private extern(C) void onDeviceReady(
    WGPURequestDeviceStatus status,
    WGPUDevice device,
    WGPUStringView message,
    void* userdata1,
    void* userdata2,
) nothrow @nogc @trusted {
    if (status == WGPURequestDeviceStatus.success) {
        *cast(WGPUDevice*) userdata1 = device;
    }
}

unittest {
    AdapterInfo ai;
    ai.setDevice("Intel(R) HD Graphics 4400");
    ai.setVendor("Intel");
    ai.backend = WGPUBackendType.d3d12;
    ai.adapterType = WGPUAdapterType.integratedGPU;
    assert(ai.device() == "Intel(R) HD Graphics 4400");
    assert(ai.vendor() == "Intel");
    assert(ai.backendName() == "DirectX 12");
    assert(ai.isIntegrated() && !ai.isSoftware());

    WGPUBackendType[4] ord;
    assert(backendFallbackOrder(WGPUBackendType.undefined, true, false, ord) == 4);
    assert(ord[0] == WGPUBackendType.d3d12 && ord[1] == WGPUBackendType.openGL && ord[2] == WGPUBackendType.vulkan);
    assert(backendFallbackOrder(WGPUBackendType.undefined, true, true, ord) == 4);
    assert(ord[0] == WGPUBackendType.vulkan && ord[1] == WGPUBackendType.d3d12);
    assert(backendFallbackOrder(WGPUBackendType.openGL, true, false, ord) == 4);
    assert(ord[0] == WGPUBackendType.openGL && ord[1] == WGPUBackendType.d3d12);
    assert(backendFallbackOrder(WGPUBackendType.undefined, false, false, ord) == 1);
    assert(ord[0] == WGPUBackendType.undefined);
}

@("gpu.adapterInfoHeadless") unittest {
    GpuContext ctx;
    GpuContext.createHeadless(ctx, 64, 64);
    scope (exit) ctx.destroy();
    immutable info = ctx.adapterInfo();
    assert(info.backend != WGPUBackendType.undefined);
    assert(info.device().length > 0);
}
