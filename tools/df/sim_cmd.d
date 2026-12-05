/// Headless simulation & Textual World Oracle subcommand (`df sim`).
///
/// Delegates to `dawnforge-player` (rebuilding lazily if missing or stale) so
/// `df` itself remains link-free with zero SDL3/WGPU dependencies.
module tools.df.sim_cmd;

import std.algorithm : startsWith;
import std.file : dirEntries, exists, SpanMode, timeLastModified;
import std.path : buildNormalizedPath;
import std.process : environment;
import std.stdio : stderr, write, writeln;
import std.string : splitLines, strip;
import tools.df.util;

@safe:

/// Entry point for `df sim ...`. Returns normalized exit code (`0` pass, `1` fail, `2` CLI error).
int runSimCommand(const(string)[] args) @trusted {
    if (args.length > 0 && (args[0] == "help" || args[0] == "-h" || args[0] == "--help")) {
        printSimHelp();
        return 0;
    }
    foreach (a; args) {
        if (a == "-h" || a == "--help") {
            printSimHelp();
            return 0;
        }
    }

    immutable repoRoot = findRepoRoot();
    immutable binPath = buildNormalizedPath(repoRoot, "dawnforge-player");

    if (needsPlayerRebuild(binPath, repoRoot)) {
        auto bres = runProcess(["dub", "build", "--config=player", "--quiet"], null, repoRoot);
        if (bres.exitCode != 0) {
            auto diags = normalizeDiagnostics(bres.stdoutText ~ "\n" ~ bres.stderrText, repoRoot);
            if (diags.length > 0) {
                foreach (d; diags) stderr.writeln(d);
            } else {
                stderr.writefln("tools/player/player_main.d:1: player build failed (exit %d)", bres.exitCode);
            }
            return 2;
        }
    }

    string[] cmd = [binPath, "--sim"];
    cmd ~= args;

    string[string] env;
    if (environment.get("DF_LOG", "").length == 0) {
        env["DF_LOG"] = "warn";
    }

    auto res = runProcess(cmd, env.length > 0 ? env : null, resolveCommandWorkDir(repoRoot));
    if (res.stdoutText.length > 0) {
        write(res.stdoutText);
    }
    if (res.stderrText.length > 0) {
        foreach (line; res.stderrText.splitLines()) {
            if (res.exitCode == 0 && line.startsWith("error: XDG_RUNTIME_DIR"))
                continue;
            if (line.strip().length > 0)
                stderr.writeln(line);
        }
    }

    if (res.exitCode == 0) return 0;
    if (res.exitCode == 2) return 2;
    return 1;
}

package bool needsPlayerRebuild(string binPath, string repoRoot) @trusted {
    if (!exists(binPath)) return true;
    immutable binTime = timeLastModified(binPath);

    static immutable string[] directDeps = [
        "tools/player/player_main.d",
        "dub.json",
    ];
    foreach (rel; directDeps) {
        immutable p = buildNormalizedPath(repoRoot, rel);
        if (exists(p) && timeLastModified(p) > binTime)
            return true;
    }

    immutable engineDir = buildNormalizedPath(repoRoot, "source", "engine");
    if (exists(engineDir)) {
        foreach (entry; dirEntries(engineDir, "*.d", SpanMode.depth)) {
            if (entry.timeLastModified > binTime)
                return true;
        }
    }
    return false;
}

private void printSimHelp() @safe {
    writeln(
`df sim — deterministic headless simulation & Textual World Oracle

Usage:
  df sim [--scene=<path.dfscene>] [--frames=<N>] [--dt=<sec>] [--seed=<N>]
         [--inputs=<path.inputs>] [--inspect-at=<f0,f1,...>]
         [--shot-at=<f0,f1,...>] [--shot-size=<WxH>] [--shot-views=<main,top,side,iso>]
         [--out=<dir>] [--fall-out-y=<Y>] [--headless-gpu]
         [--assert-no-gc] [--assert-no-warnings] [--json]

Defaults:
  --scene=assets/scenes/arena_01.dfscene (if present)
  --seed=42  --dt=0.016667  --out=/tmp/df-sim
  --shot-size=512x288 (1 view) or 768x432 (2..4 views)  --shot-views=main`
    );
}

@("sim_cmd: help flags return 0")
@safe unittest {
    assert(runSimCommand(["help"]) == 0);
    assert(runSimCommand(["--help"]) == 0);
    assert(runSimCommand(["--scene=foo.dfscene", "--help"]) == 0);
}
