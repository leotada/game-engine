/// Offline WGSL shader validation subcommand (`df shader check`).
module tools.df.shader_cmd;

import std.algorithm : startsWith;
import std.file : exists, timeLastModified;
import std.format : format;
import std.path : buildNormalizedPath;
import std.stdio : stderr, write, writeln;
import std.string : strip;
import tools.df.util;

@safe:

private immutable string[] shaderCheckDeps = [
    "tools/shader_check/main.d",
    "source/bindings/wgpu.d",
    "source/engine/gpu/context.d",
    "source/engine/gpu/shader.d",
    "source/engine/hotreload/shader_source.d",
    "source/engine/core/log.d",
];

/// Entry point for `df shader ...`. Returns process exit code.
int runShaderCommand(const(string)[] args) @trusted {
    if (args.length == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help") {
        printShaderHelp();
        return 0;
    }

    immutable sub = args[0];
    const(string)[] rest = args.length > 1 ? args[1 .. $] : [];

    if (sub != "check") {
        stderr.writefln("df shader: unknown subcommand `%s` (expected `check`)", sub);
        return 2;
    }

    immutable repoRoot = findRepoRoot();
    immutable binPath = buildNormalizedPath(repoRoot, "dawnforge-shader-check");

    if (needsRebuild(binPath, repoRoot)) {
        auto bres = runProcess(["dub", "build", "--config=shader-check", "--quiet"], null, repoRoot);
        if (bres.exitCode != 0) {
            auto diags = normalizeDiagnostics(bres.stdoutText ~ "\n" ~ bres.stderrText, repoRoot);
            if (diags.length > 0) {
                foreach (d; diags) stderr.writeln(d);
            } else {
                stderr.writefln("tools/shader_check/main.d:1: shader-check build failed (exit %d)", bres.exitCode);
            }
            return 1;
        }
    }

    string[] cmd = [binPath];
    cmd ~= rest;
    auto res = runProcess(cmd, null, resolveCommandWorkDir(repoRoot));
    if (res.stdoutText.length > 0) {
        write(res.stdoutText);
    }
    if (res.stderrText.length > 0) {
        // Filter out benign Mesa/XDG_RUNTIME_DIR warnings in headless sandboxes unless failing.
        import std.string : splitLines;
        foreach (line; res.stderrText.splitLines()) {
            if (res.exitCode == 0 && line.startsWith("error: XDG_RUNTIME_DIR")) continue;
            if (line.strip().length > 0) stderr.writeln(line);
        }
    }
    return res.exitCode;
}

package bool needsRebuild(string binPath, string repoRoot) @trusted {
    if (!exists(binPath)) return true;
    immutable binTime = timeLastModified(binPath);
    foreach (rel; shaderCheckDeps) {
        immutable p = buildNormalizedPath(repoRoot, rel);
        if (exists(p) && timeLastModified(p) > binTime) {
            return true;
        }
    }
    return false;
}

private void printShaderHelp() @safe {
    writeln(
`df shader — offline WGSL shader tools

Usage:
  df shader check [paths...] [-D <NAME>] [--define=<NAME>] [--base-dir=<dir>] [--json]
      Preprocess and validate WGSL shaders via a headless WGPU device.
      With no paths, checks all top-level shaders in assets/shaders/*.wgsl.`
    );
}

@("shader_cmd: help and unknown subcommand handling")
@safe unittest {
    assert(runShaderCommand(["help"]) == 0);
    assert(runShaderCommand(["--help"]) == 0);
    assert(runShaderCommand(["bogus"]) == 2);
}
