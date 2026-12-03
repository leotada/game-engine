/// Shader module creation — wraps WGSL source into WGPUShaderModule with layout validation.
module engine.gpu.shader;

import bindings.wgpu;
import engine.core.log;
import engine.core.pod : isPod;
import engine.gpu.context : GpuContext;

@safe:

/// Compile-time verification that uniform buffers conform to WGSL 16-byte alignment and POD restrictions.
enum bool isValidUniformStruct(T) = isPod!T && (T.sizeof % 16 == 0);

mixin template ValidateUniformLayout(T) {
    static assert(isPod!T, "Uniform struct '" ~ T.stringof ~ "' must be a plain POD struct (no GC references)");
    static assert(T.sizeof % 16 == 0, "Uniform struct '" ~ T.stringof ~ "' size must be a multiple of 16 bytes for WebGPU alignment (got " ~ T.sizeof.stringof ~ " bytes)");
}

/// Create a shader module from a null-terminated C string.
WGPUShaderModule createShaderModule(WGPUDevice device, const(char)* wgslCode) nothrow @nogc @trusted {
    if (wgslCode is null) return null;
    WGPUShaderSourceWGSL wgslSource;
    wgslSource.chain.sType = WGPUSType.shaderSourceWGSL;
    wgslSource.chain.next  = null;
    wgslSource.code        = wgpuStringView(wgslCode);

    WGPUShaderModuleDescriptor desc;
    desc.nextInChain = cast(WGPUChainedStruct*) &wgslSource;

    auto mod = wgpuDeviceCreateShaderModule(device, &desc);
    if (mod is null) {
        err("Failed to create shader module");
    }
    return mod;
}

/// Create a shader module from a slice of characters without requiring extra null termination.
WGPUShaderModule createShaderModule(WGPUDevice device, scope const(char)[] wgslSlice, const(char)* label = null) nothrow @nogc @trusted {
    if (wgslSlice.length == 0) return null;
    WGPUShaderSourceWGSL wgslSource;
    wgslSource.chain.sType = WGPUSType.shaderSourceWGSL;
    wgslSource.chain.next  = null;
    wgslSource.code        = WGPUStringView(wgslSlice.ptr, wgslSlice.length);

    WGPUShaderModuleDescriptor desc;
    desc.nextInChain = cast(WGPUChainedStruct*) &wgslSource;
    if (label !is null) {
        desc.label = wgpuStringView(label);
    }

    auto mod = wgpuDeviceCreateShaderModule(device, &desc);
    if (mod is null) {
        err("Failed to create shader module");
    }
    return mod;
}

/// Result of offline WGSL shader validation (`validateWgsl`).
struct ShaderCheckResult {
    bool ok = false;
    WGPUErrorType errorType = WGPUErrorType.noError;
    uint line = 0;   /// 1-based line parsed from WGPU/Naga diagnostic, or 0 if unavailable
    uint column = 0; /// 1-based column parsed from WGPU/Naga diagnostic, or 0 if unavailable
    private char[2048] _messageBuf = 0;
    private uint _messageLen = 0;

    const(char)[] message() const return nothrow @nogc {
        return _messageBuf[0 .. _messageLen];
    }

    package(engine) void setMessage(scope const(char)[] msg) nothrow @nogc {
        immutable n = msg.length < _messageBuf.length ? msg.length : _messageBuf.length;
        if (n > 0)
            _messageBuf[0 .. n] = msg[0 .. n];
        _messageLen = cast(uint) n;
    }
}
static assert(isPod!ShaderCheckResult);

private struct ErrorScopeCapture {
    bool done = false;
    WGPUPopErrorScopeStatus status = WGPUPopErrorScopeStatus.success;
    WGPUErrorType errorType = WGPUErrorType.noError;
    ShaderCheckResult* result = null;
}

private extern(C) void onPopErrorScope(
    WGPUPopErrorScopeStatus status,
    WGPUErrorType type,
    WGPUStringView message,
    void* userdata1,
    void* userdata2,
) nothrow @nogc @trusted {
    auto cap = cast(ErrorScopeCapture*) userdata1;
    if (cap is null) return;
    cap.done = true;
    cap.status = status;
    cap.errorType = type;
    if (cap.result !is null && message.data !is null && message.length > 0) {
        cap.result.setMessage(message.data[0 .. message.length]);
    }
}

/// Validate WGSL source against `gpu` without aborting, using a WGPU validation error scope.
ShaderCheckResult validateWgsl(ref GpuContext gpu,
                               scope const(char)[] wgslSlice,
                               scope const(char)[] label = null) nothrow @nogc @trusted {
    ShaderCheckResult res;
    auto dev = gpu.getDevice();
    if (dev is null) {
        res.errorType = WGPUErrorType.validation;
        res.setMessage("GPU device is null");
        return res;
    }
    if (wgslSlice.length == 0) {
        res.errorType = WGPUErrorType.validation;
        res.setMessage("Empty WGSL source");
        return res;
    }

    wgpuDevicePushErrorScope(dev, WGPUErrorFilter.validation);

    WGPUShaderSourceWGSL wgslSource;
    wgslSource.chain.sType = WGPUSType.shaderSourceWGSL;
    wgslSource.chain.next  = null;
    wgslSource.code        = WGPUStringView(wgslSlice.ptr, wgslSlice.length);

    WGPUShaderModuleDescriptor desc;
    desc.nextInChain = cast(WGPUChainedStruct*) &wgslSource;
    if (label.length > 0) {
        desc.label = WGPUStringView(label.ptr, label.length);
    }

    auto mod = wgpuDeviceCreateShaderModule(dev, &desc);
    if (mod !is null) {
        wgpuShaderModuleRelease(mod);
    }

    ErrorScopeCapture cap;
    cap.result = &res;

    WGPUPopErrorScopeCallbackInfo cbInfo;
    cbInfo.mode = WGPUCallbackMode.allowProcessEvents;
    cbInfo.callback = &onPopErrorScope;
    cbInfo.userdata1 = cast(void*) &cap;

    wgpuDevicePopErrorScope(dev, cbInfo);
    if (gpu.getInstance() !is null) {
        wgpuInstanceProcessEvents(gpu.getInstance());
    }
    if (!cap.done) {
        wgpuDevicePoll(dev, WGPU_TRUE, null);
    }

    res.errorType = cap.errorType;
    if (cap.done && cap.status == WGPUPopErrorScopeStatus.success && cap.errorType == WGPUErrorType.noError) {
        res.ok = true;
    } else {
        res.ok = false;
        if (res._messageLen == 0) {
            res.setMessage("WGSL validation failed");
        }
        parseWgslLocation(res.message(), res.line, res.column);
    }
    return res;
}

/// Extract 1-based `:line:col` from Naga/wgpu-native error diagnostics (e.g. `┌─ shader.wgsl:12:5`).
package(engine) void parseWgslLocation(scope const(char)[] msg, out uint line, out uint column) pure nothrow @nogc {
    line = 0;
    column = 0;
    size_t i = 0;
    while (i < msg.length) {
        if (msg[i] == ':' && i + 1 < msg.length && msg[i + 1] >= '0' && msg[i + 1] <= '9') {
            size_t j = i + 1;
            uint l = 0;
            while (j < msg.length && msg[j] >= '0' && msg[j] <= '9') {
                l = l * 10 + cast(uint)(msg[j] - '0');
                j++;
            }
            if (j < msg.length && msg[j] == ':' && j + 1 < msg.length && msg[j + 1] >= '0' && msg[j + 1] <= '9') {
                size_t k = j + 1;
                uint c = 0;
                while (k < msg.length && msg[k] >= '0' && msg[k] <= '9') {
                    c = c * 10 + cast(uint)(msg[k] - '0');
                    k++;
                }
                line = l;
                column = c;
                return;
            }
            if (line == 0 && l > 0) {
                line = l;
            }
        }
        i++;
    }
}

@("shader: parseWgslLocation extracts line and column from Naga diagnostics")
@safe pure nothrow @nogc unittest {
    uint ln, col;
    parseWgslLocation("Shader validation error:\n  ┌─ test.wgsl:14:9\n   |\n14 |   let x = foo;\n", ln, col);
    assert(ln == 14 && col == 9);

    parseWgslLocation("unknown error without coordinates", ln, col);
    assert(ln == 0 && col == 0);
}
