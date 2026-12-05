/// Shared process execution, path, JSON, and diagnostic formatting helpers for `df`.
module tools.df.util;

import std.algorithm : canFind, endsWith, startsWith;
import std.array : appender;
import std.conv : to;
import std.file : exists, getcwd;
import std.format : format;
import std.path : buildNormalizedPath, dirName, isAbsolute, relativePath;
import std.regex : ctRegex, matchFirst;
import std.string : indexOf, splitLines, strip, stripLeft;

@safe:

struct ProcessResult {
    int exitCode;
    string stdoutText;
    string stderrText;
    long elapsedMs;
}

/// Executes `args` capturing stdout and stderr concurrently, returning exit code and elapsed ms.
ProcessResult runProcess(const(string)[] args,
                         const(string)[string] env = null,
                         string workDir = null) @trusted {
    import core.thread : Thread;
    import core.time : MonoTime;
    import std.process : Config, pipeProcess, Redirect, wait;

    immutable startTime = MonoTime.currTime;
    auto pipes = pipeProcess(
        args,
        Redirect.stdout | Redirect.stderr,
        env,
        Config.none,
        workDir.length > 0 ? workDir : null,
    );

    auto errBuf = appender!string();
    auto errThread = new Thread({
        ubyte[4096] chunk = void;
        while (true) {
            auto got = pipes.stderr.rawRead(chunk[]);
            if (got.length == 0) break;
            errBuf.put(cast(const(char)[]) got);
        }
    });
    errThread.start();

    auto outBuf = appender!string();
    ubyte[4096] outChunk = void;
    while (true) {
        auto got = pipes.stdout.rawRead(outChunk[]);
        if (got.length == 0) break;
        outBuf.put(cast(const(char)[]) got);
    }

    errThread.join();
    immutable code = wait(pipes.pid);
    immutable elapsedMs = (MonoTime.currTime - startTime).total!"msecs";

    return ProcessResult(code, outBuf.data, errBuf.data, elapsedMs);
}

private immutable dmdDiagRe = ctRegex!(
    r"^(.+?)\((\d+)(?:,(\d+))?\):\s*(Error|Warning|Deprecation):\s*(.+)$");
private immutable dmdInstRe = ctRegex!(
    r"^(.+?)\((\d+)(?:,(\d+))?\):\s*(instantiated from here:\s*.+)$");
private immutable assertErrRe = ctRegex!(
    r"^[\w\.]+(?:AssertError|Error|Exception)@(.+?)\((\d+)\):\s*(.+)$");
private immutable stackFrameRe = ctRegex!(
    r"^(source/[^\s:]+|tools/[^\s:]+):(\d+)\s+(.*)$");
private immutable lintLineRe = ctRegex!(
    r"^\s*([^\s:][^:]*):(\d+):\s+(.+)$");

/// Normalizes DMD/LDC compiler errors, assertion failures, and lint lines into `path:line: message`.
string[] normalizeDiagnostics(string output, string repoRoot = null) @trusted {
    string[] lines;
    bool inStackTrace = false;
    bool capturedStackFrame = false;

    foreach (rawLine; output.splitLines()) {
        immutable trimmed = rawLine.strip();
        if (trimmed.length == 0) continue;

        if (auto m = matchFirst(rawLine, dmdDiagRe)) {
            inStackTrace = false;
            immutable file = toRepoRelPath(m[1].idup, repoRoot);
            immutable lineNo = m[2];
            immutable kind = m[4];
            immutable msg = m[5].strip();
            if (kind == "Error") {
                lines ~= format("%s:%s: %s", file, lineNo, msg);
            } else {
                lines ~= format("%s:%s: %s: %s", file, lineNo, kind, msg);
            }
            continue;
        }

        if (auto m = matchFirst(rawLine, dmdInstRe)) {
            immutable file = toRepoRelPath(m[1].idup, repoRoot);
            lines ~= format("%s:%s: %s", file, m[2], m[4].strip());
            continue;
        }

        if (auto m = matchFirst(trimmed, assertErrRe)) {
            immutable file = toRepoRelPath(m[1].idup, repoRoot);
            lines ~= format("%s:%s: %s", file, m[2], m[3].strip());
            inStackTrace = true;
            capturedStackFrame = false;
            continue;
        }

        if (inStackTrace) {
            if (trimmed.startsWith("---")) continue;
            if (!capturedStackFrame) {
                if (auto m = matchFirst(trimmed, stackFrameRe)) {
                    immutable file = toRepoRelPath(m[1].idup, repoRoot);
                    lines ~= format("%s:%s: frame: %s", file, m[2], m[3].strip());
                    capturedStackFrame = true;
                }
            }
            continue;
        }

        if (trimmed.startsWith("lint: GC-safe")
            || (trimmed.startsWith("lint: ") && (trimmed.endsWith("violation(s)") || trimmed.canFind("error(s)")))) {
            continue;
        }

        if (auto m = matchFirst(rawLine, lintLineRe)) {
            immutable file = toRepoRelPath(m[1].idup, repoRoot);
            immutable msg = m[3].strip();
            if (msg.startsWith("[")) {
                lines ~= format("%s:%s: %s", file, m[2], msg);
            } else {
                lines ~= format("%s:%s: [lint] %s", file, m[2], msg);
            }
            continue;
        }
    }

    // Fallback for linker errors or unstructured failures.
    if (lines.length == 0) {
        foreach (rawLine; output.splitLines()) {
            immutable trimmed = rawLine.strip();
            if (trimmed.length == 0) continue;
            if (trimmed.startsWith("Error:") || trimmed.canFind("undefined reference")
                || trimmed.canFind("cannot find -l") || trimmed.startsWith("ERROR:")) {
                lines ~= trimmed;
                if (lines.length >= 12) break;
            }
        }
    }

    return lines;
}

/// Returns true if compiler/linker output indicates missing native libraries rather than a D syntax/type error.
bool isLinkerOrNativeError(string output) pure nothrow @safe {
    return output.canFind("Error: linker exited with status")
        || output.canFind("undefined reference to")
        || output.canFind("cannot find -l")
        || output.canFind("box3d_import")
        || output.canFind("recast_import")
        || output.canFind("stb_vorbis_import")
        || output.canFind("collect2: error: ld returned");
}

/// Formats milliseconds as a compact seconds string (e.g. `0.24s`, `12.3s`).
string formatElapsed(long elapsedMs) pure @safe {
    if (elapsedMs < 0) elapsedMs = 0;
    immutable secs = cast(double) elapsedMs / 1000.0;
    return elapsedMs < 10_000 ? format("%.2fs", secs) : format("%.1fs", secs);
}

/// Walks up from `startDir` looking for `dub.json` + `source/engine`.
package string findRepoRootFrom(string startDir) @trusted {
    if (startDir.length == 0)
        return null;
    auto cur = buildNormalizedPath(startDir);
    while (cur.length > 1) {
        if (exists(buildNormalizedPath(cur, "dub.json"))
            && exists(buildNormalizedPath(cur, "source", "engine"))) {
            return cur;
        }
        immutable parent = dirName(cur);
        if (parent == cur) break;
        cur = parent;
    }
    return null;
}

/// Finds the Dawnforge engine root: first walking up from `cwd`, then walking
/// up from the `df` executable directory (`thisExePath`), falling back to `cwd`.
string findRepoRoot() @trusted {
    import std.file : thisExePath;
    if (auto fromCwd = findRepoRootFrom(getcwd()))
        return fromCwd;
    try {
        if (auto fromExe = findRepoRootFrom(dirName(thisExePath())))
            return fromExe;
    } catch (Exception) {}
    return getcwd();
}

/// Returns `repoRoot` when `cwd` is the Dawnforge repo itself (or a non-project
/// subdirectory of it), or `null` (inherit caller's `cwd`) when invoked from an
/// external game project (including nested projects like `examples/external-game`).
string resolveCommandWorkDir(string repoRoot) @trusted {
    immutable cwd = buildNormalizedPath(getcwd());
    immutable root = buildNormalizedPath(repoRoot);
    if (cwd == root)
        return root;
    immutable rel = relativePath(cwd, root);
    if (rel.startsWith("..") || isAbsolute(rel))
        return null;
    string cur = cwd;
    while (cur != root && cur.length > root.length) {
        if (exists(buildNormalizedPath(cur, "dub.json")))
            return null;
        immutable parent = dirName(cur);
        if (parent == cur) break;
        cur = parent;
    }
    return root;
}

/// Converts `path` to a repository-relative path when possible.
string toRepoRelPath(string path, string repoRoot = null) @trusted {
    if (path.length == 0) return path;
    if (repoRoot.length > 0 && isAbsolute(path)) {
        immutable rel = relativePath(buildNormalizedPath(path), buildNormalizedPath(repoRoot));
        if (!rel.startsWith("..")) return rel;
    }
    if (path.startsWith("./")) return path[2 .. $];
    return path;
}

/// Escapes a string for JSON output (without outer quotes).
string jsonEscape(scope const(char)[] s) pure @safe {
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

@("util: normalizeDiagnostics handles DMD errors, warnings, assertions, and lint")
@safe unittest {
    immutable sample =
        "source/engine/math/quat.d(12,5): Error: undefined identifier `foo`\n" ~
        "        immutable x = foo;\n" ~
        "                      ^\n" ~
        "source/engine/math/vec.d(44): Warning: statement is not reachable\n";
    auto diags = normalizeDiagnostics(sample);
    assert(diags.length == 2);
    assert(diags[0] == "source/engine/math/quat.d:12: undefined identifier `foo`");
    assert(diags[1] == "source/engine/math/vec.d:44: Warning: statement is not reachable");

    immutable assertSample =
        "core.exception.AssertError@source/engine/core/pod.d(88): Assertion failure\n" ~
        "----------------\n" ~
        "source/engine/core/pod.d:88 void engine.core.pod.__unittest_L85_C1()\n";
    auto assertDiags = normalizeDiagnostics(assertSample);
    assert(assertDiags.length == 2);
    assert(assertDiags[0] == "source/engine/core/pod.d:88: Assertion failure");
    assert(assertDiags[1].startsWith("source/engine/core/pod.d:88: frame:"));

    immutable lintSample =
        "lint: GC-safe violations:\n" ~
        "  source/engine/foo.d:19: struct Foo has GC-traced field `string name`\n" ~
        "lint: 1 violation(s)\n";
    auto lintDiags = normalizeDiagnostics(lintSample);
    assert(lintDiags.length == 1);
    assert(lintDiags[0] == "source/engine/foo.d:19: [lint] struct Foo has GC-traced field `string name`");

    immutable structuredLint =
        "source/engine/bad.d:4: [missing-safe] module must declare top-level `@safe:`\n" ~
        "lint: 1 error(s), 0 warning(s) (12ms)\n";
    auto sDiags = normalizeDiagnostics(structuredLint);
    assert(sDiags.length == 1);
    assert(sDiags[0] == "source/engine/bad.d:4: [missing-safe] module must declare top-level `@safe:`");
}

@("util: isLinkerOrNativeError distinguishes linker failures from compile errors")
@safe unittest {
    assert(isLinkerOrNativeError("undefined reference to `b2CreateWorld`\nError: linker exited with status 1"));
    assert(!isLinkerOrNativeError("source/foo.d(3,1): Error: semicolon expected"));
}

@("util: findRepoRootFrom and resolveCommandWorkDir handle engine and external dirs")
@trusted unittest {
    immutable root = findRepoRoot();
    if (exists(buildNormalizedPath(root, "source", "engine"))) {
        assert(findRepoRootFrom(root) == buildNormalizedPath(root));
        assert(findRepoRootFrom(buildNormalizedPath(root, "tools", "df")) == buildNormalizedPath(root));
        assert(findRepoRootFrom("/tmp") is null);
    }
}
