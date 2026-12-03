/// Offline WGSL shader validator helper (`dawnforge-shader-check`).
///
/// Creates one headless `GpuContext`, preprocesses `.wgsl` files with
/// `engine.hotreload.shader_source.preprocessShader`, validates them via
/// `engine.gpu.shader.validateWgsl`, and prints 1-line summary on success
/// or `path:line: message` errors on failure.
module tools.shader_check.main;

import core.time : MonoTime;
import std.algorithm : canFind, endsWith, sort, startsWith;
import std.array : appender;
import std.file : dirEntries, exists, isDir, readText, SpanMode;
import std.format : format;
import std.path : buildNormalizedPath, relativePath;
import std.process : environment;
import std.stdio : stderr, writeln, writefln;
import std.string : indexOf, splitLines, strip;

import engine.core.log : LogLevel, setLogLevel;
import engine.gpu.context : GpuContext;
import engine.gpu.shader : ShaderCheckResult, validateWgsl;
import engine.hotreload.shader_source : preprocessShader;

@safe:

private struct Options {
    string[] paths;
    string[] defines;
    string baseDir = "assets/shaders";
    bool jsonOutput = false;
}

private struct ShaderError {
    string path;
    uint line;
    string message;
}

version (unittest) {
    // `dub test` provides its own main.
} else {
    int main(string[] args) @trusted {
        if (environment.get("DF_LOG", "").length == 0) {
            setLogLevel(LogLevel.err);
        }

        Options opts;
        if (!parseArgs(args[1 .. $], opts)) {
            return 2;
        }

        string[] targets = opts.paths;
        if (targets.length == 0) {
            targets = collectDefaultShaders(opts.baseDir);
        }

        if (targets.length == 0) {
            if (opts.jsonOutput) {
                writeln(`{"ok":true,"checked":0,"elapsed":"0.00s","errors":[]}`);
            } else {
                writeln("ok: 0 shaders checked (0.00s)");
            }
            return 0;
        }

        immutable start = MonoTime.currTime;

        GpuContext gpu;
        GpuContext.createHeadless(gpu, 1, 1);
        scope (exit) gpu.destroy();

        ShaderError[] errors;
        size_t checked = 0;

        foreach (path; targets) {
            checked++;
            if (!exists(path)) {
                errors ~= ShaderError(path, 1, "shader file not found");
                continue;
            }

            string src;
            try {
                src = readText(path);
            } catch (Exception e) {
                errors ~= ShaderError(path, 1, e.msg);
                continue;
            }

            immutable relVirtual = toVirtualPath(path, opts.baseDir);
            auto pre = preprocessShader(src, relVirtual, opts.defines, opts.baseDir);
            if (!pre.success) {
                errors ~= ShaderError(path, 1, pre.errorMessage.length > 0 ? pre.errorMessage : "preprocessing failed");
                continue;
            }

            auto res = validateWgsl(gpu, pre.code, path);
            if (!res.ok) {
                immutable msg = extractConciseError(res.message());
                immutable uint errLine = res.line > 0 ? res.line : 1;
                errors ~= ShaderError(path, errLine, msg);
            }
        }

        immutable elapsedMs = (MonoTime.currTime - start).total!"msecs";
        immutable elapsedStr = formatElapsed(elapsedMs);
        immutable bool ok = errors.length == 0;

        if (opts.jsonOutput) {
            auto errJson = appender!string();
            foreach (i, e; errors) {
                if (i > 0) errJson.put(",");
                errJson.put(format(`{"path":"%s","line":%u,"message":"%s"}`,
                    jsonEscape(e.path), e.line, jsonEscape(e.message)));
            }
            writefln(`{"ok":%s,"checked":%u,"elapsed":"%s","errors":[%s]}`,
                ok ? "true" : "false", checked, jsonEscape(elapsedStr), errJson.data);
            return ok ? 0 : 1;
        }

        if (ok) {
            writefln("ok: %u shaders valid (%s)", checked, elapsedStr);
            return 0;
        }

        foreach (e; errors) {
            stderr.writefln("%s:%u: %s", e.path, e.line, e.message);
        }
        return 1;
    }
}

private bool parseArgs(const(string)[] args, out Options opts) @trusted {
    size_t i = 0;
    while (i < args.length) {
        immutable a = args[i];
        if (a == "--json") {
            opts.jsonOutput = true;
        } else if (a == "-D") {
            if (i + 1 >= args.length) {
                stderr.writeln("df shader check: -D requires a symbol name");
                return false;
            }
            opts.defines ~= args[++i];
        } else if (a.startsWith("-D") && a.length > 2) {
            opts.defines ~= a[2 .. $];
        } else if (a.startsWith("--define=")) {
            opts.defines ~= a["--define=".length .. $];
        } else if (a.startsWith("--base-dir=")) {
            opts.baseDir = a["--base-dir=".length .. $];
        } else if (a.startsWith("-")) {
            stderr.writefln("df shader check: unknown flag `%s`", a);
            return false;
        } else {
            opts.paths ~= a;
        }
        i++;
    }
    return true;
}

private string[] collectDefaultShaders(string baseDir) @trusted {
    if (!exists(baseDir) || !isDir(baseDir)) return null;
    string[] files;
    foreach (entry; dirEntries(baseDir, "*.wgsl", SpanMode.shallow)) {
        if (!entry.isDir) {
            files ~= buildNormalizedPath(entry.name);
        }
    }
    files.sort();
    return files;
}

private string toVirtualPath(string path, string baseDir) @trusted {
    import std.path : absolutePath, isAbsolute;
    immutable normPath = buildNormalizedPath(path);
    immutable normBase = buildNormalizedPath(baseDir);
    if (normPath.startsWith(normBase ~ "/")) {
        return normPath[normBase.length + 1 .. $];
    }
    if (isAbsolute(normPath) && !isAbsolute(normBase)) {
        return relativePath(normPath, buildNormalizedPath(absolutePath(normBase)));
    }
    return relativePath(normPath, normBase);
}

/// Condense multi-line Naga/WGPU validation output into a single concise message.
private string extractConciseError(scope const(char)[] raw) pure @safe {
    string fallback;
    foreach (rawLine; raw.splitLines()) {
        const trimmed = rawLine.strip();
        if (trimmed.length == 0) continue;
        if (trimmed.startsWith("error:")) {
            return trimmed["error:".length .. $].strip().idup;
        }
        if (fallback.length == 0 && !trimmed.startsWith("Shader") && !trimmed.startsWith("┌─") && !trimmed.startsWith("│")) {
            fallback = trimmed.idup;
        }
    }
    if (fallback.length > 0) return fallback;
    foreach (rawLine; raw.splitLines()) {
        const trimmed = rawLine.strip();
        if (trimmed.length > 0) return trimmed.idup;
    }
    return "WGSL validation error";
}

private string formatElapsed(long elapsedMs) pure @safe {
    if (elapsedMs < 0) elapsedMs = 0;
    immutable secs = cast(double) elapsedMs / 1000.0;
    return elapsedMs < 10_000 ? format("%.2fs", secs) : format("%.1fs", secs);
}

private string jsonEscape(scope const(char)[] s) pure @safe {
    auto buf = appender!string();
    foreach (char c; s) {
        switch (c) {
            case '"':  buf.put(`\"`); break;
            case '\\': buf.put(`\\`); break;
            case '\n': buf.put(`\n`); break;
            case '\r': buf.put(`\r`); break;
            case '\t': buf.put(`\t`); break;
            default:
                if (cast(ubyte) c < 0x20) {
                    buf.put(format(`\u%04x`, cast(uint) c));
                } else {
                    buf.put(c);
                }
                break;
        }
    }
    return buf.data;
}
