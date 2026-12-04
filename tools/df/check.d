/// Quiet lint + targeted unittest runner (`df check`).
module tools.df.check;

import std.algorithm : canFind, endsWith, startsWith;
import std.conv : to;
import std.file : exists, remove, tempDir, timeLastModified;
import std.format : format;
import std.path : buildNormalizedPath, dirName;
import std.regex : ctRegex, matchFirst;
import std.stdio : stderr, writeln, writefln;
import std.string : replace, splitLines, strip;
import tools.df.util;

@safe:

struct CheckOptions {
    string target;
    string[] rules;
    bool lintOnly = false;
    bool runAll = false;
    bool jsonOutput = false;
}

private immutable passedModulesRe = ctRegex!(r"(\d+)\s+modules passed unittests");

/// Entry point for `df check ...`. Returns process exit code.
int runCheckCommand(const(string)[] args) @trusted {
    CheckOptions opts;
    foreach (a; args) {
        if (a == "--lint-only") {
            opts.lintOnly = true;
        } else if (a == "--all") {
            opts.runAll = true;
        } else if (a == "--json") {
            opts.jsonOutput = true;
        } else if (a.startsWith("--rule=")) {
            immutable rid = a["--rule=".length .. $];
            if (rid.length == 0) {
                stderr.writeln("df check: empty value for --rule=");
                return 2;
            }
            opts.rules ~= rid;
        } else if (a.startsWith("-")) {
            stderr.writefln("df check: unknown flag `%s`", a);
            return 2;
        } else if (opts.target.length == 0) {
            opts.target = a;
        } else {
            stderr.writefln("df check: unexpected argument `%s`", a);
            return 2;
        }
    }

    import core.time : MonoTime;
    immutable start = MonoTime.currTime;
    immutable repoRoot = findRepoRoot();

    string[] errors;
    bool lintClean = true;

    // 1. Run automated guardrail lint (building dawnforge-lint only when missing/stale).
    auto lintErrors = runLint(repoRoot, opts.rules);
    if (lintErrors.length > 0) {
        lintClean = false;
        errors ~= lintErrors;
    }

    size_t modulesTested = 0;
    string scopeLabel = opts.lintOnly ? "lint" : (opts.target.length > 0 && !opts.runAll ? opts.target : "library");

    // 2. Run unit tests unless --lint-only.
    if (!opts.lintOnly) {
        if (opts.target.length > 0 && !opts.runAll) {
            immutable resolved = resolveTestTarget(opts.target, repoRoot);
            if (resolved.length == 0) {
                errors ~= format("%s:1: target module or file not found", opts.target);
            } else {
                bool needFallback = false;
                auto testErrors = runSingleModuleTest(resolved, repoRoot, modulesTested, needFallback);
                if (needFallback) {
                    scopeLabel = opts.target ~ " (via library)";
                    testErrors = runLibraryTests(repoRoot, modulesTested);
                }
                errors ~= testErrors;
            }
        } else {
            errors ~= runLibraryTests(repoRoot, modulesTested);
        }
    }

    immutable elapsedMs = (MonoTime.currTime - start).total!"msecs";
    immutable ok = errors.length == 0;

    if (opts.jsonOutput) {
        writefln(
            `{"ok":%s,"scope":"%s","modules":%s,"lintClean":%s,"elapsed":"%s","errors":[%s]}`,
            ok ? "true" : "false",
            jsonEscape(scopeLabel),
            modulesTested,
            lintClean ? "true" : "false",
            jsonEscape(formatElapsed(elapsedMs)),
            formatJsonErrors(errors),
        );
        return ok ? 0 : 1;
    }

    if (ok) {
        if (opts.lintOnly) {
            writefln("ok: lint (0 violations, %s)", formatElapsed(elapsedMs));
        } else {
            writefln("ok: %s (%s modules, lint clean, %s)",
                scopeLabel, modulesTested, formatElapsed(elapsedMs));
        }
        return 0;
    }

    foreach (e; errors) {
        stderr.writeln(e);
    }
    return 1;
}

private string formatJsonErrors(const(string)[] errors) @safe {
    string outStr;
    foreach (i, e; errors) {
        if (i > 0) outStr ~= ",";
        outStr ~= `"` ~ jsonEscape(e) ~ `"`;
    }
    return outStr;
}

private string[] runLint(string repoRoot, const(string)[] rules = null) @trusted {
    immutable lintBin = buildNormalizedPath(repoRoot, "dawnforge-lint");
    immutable lintSrc = buildNormalizedPath(repoRoot, "tools", "lint.d");

    bool needBuild = !exists(lintBin);
    if (!needBuild && exists(lintSrc)) {
        if (timeLastModified(lintSrc) > timeLastModified(lintBin)) {
            needBuild = true;
        }
    }

    if (needBuild) {
        auto bres = runProcess(["dub", "build", "--config=lint", "--quiet"], null, repoRoot);
        if (bres.exitCode != 0) {
            auto diags = normalizeDiagnostics(bres.stdoutText ~ "\n" ~ bres.stderrText, repoRoot);
            return diags.length > 0 ? diags : [format("tools/lint.d:1: lint build failed (exit %d)", bres.exitCode)];
        }
    }

    string[] cmd = [lintBin, "--quiet"];
    foreach (r; rules) {
        cmd ~= "--rule=" ~ r;
    }
    auto res = runProcess(cmd, null, repoRoot);
    if (res.exitCode == 0) return null;
    auto diags = normalizeDiagnostics(res.stdoutText ~ "\n" ~ res.stderrText, repoRoot);
    return diags.length > 0 ? diags : ["tools/lint.d:1: lint failed"];
}

private string[] runSingleModuleTest(string relPath, string repoRoot,
                                     out size_t modulesTested, out bool needFallback) @trusted {
    import std.process : thisProcessID;
    immutable pid = thisProcessID();
    immutable tmpBin = buildNormalizedPath(tempDir(), format("df_check_%s", pid));
    immutable tmpObj = tmpBin ~ ".o";
    scope (exit) {
        if (exists(tmpBin)) remove(tmpBin);
        if (exists(tmpObj)) remove(tmpObj);
    }

    string[] cmd = [
        "dmd",
        "-unittest",
        "-main",
        "-i",
        "-preview=dip1000",
        "-defaultlib=libphobos2.so",
        "-Isource",
        "-Itools",
        "-Ivendor/zipd",
        "-Isource/bindings/box3d",
        "-Isource/bindings/recast",
        "-Jassets/shaders",
        "-version=NoSDL",
        "-version=NoWGPU",
        "-of=" ~ tmpBin,
        relPath,
    ];

    auto cres = runProcess(cmd, null, repoRoot);
    if (cres.exitCode != 0) {
        immutable combined = cres.stdoutText ~ "\n" ~ cres.stderrText;
        if (isLinkerOrNativeError(combined)) {
            needFallback = true;
            return null;
        }
        auto diags = normalizeDiagnostics(combined, repoRoot);
        return diags.length > 0 ? diags : [format("%s:1: compilation failed (exit %d)", relPath, cres.exitCode)];
    }

    auto tres = runProcess([tmpBin], ["DF_LOG": "off"], repoRoot);
    immutable combinedTest = tres.stdoutText ~ "\n" ~ tres.stderrText;
    modulesTested = parsePassedModules(combinedTest);
    if (tres.exitCode == 0) return null;

    auto diags = normalizeDiagnostics(combinedTest, repoRoot);
    return diags.length > 0 ? diags : [format("%s:1: unit tests failed (exit %d)", relPath, tres.exitCode)];
}

private string[] runLibraryTests(string repoRoot, out size_t modulesTested) @trusted {
    auto res = runProcess(["dub", "test", "--config=library", "--quiet"], ["DF_LOG": "off"], repoRoot);
    immutable combined = res.stdoutText ~ "\n" ~ res.stderrText;
    modulesTested = parsePassedModules(combined);
    if (res.exitCode == 0) return null;

    auto diags = normalizeDiagnostics(combined, repoRoot);
    return diags.length > 0 ? diags : [format("dub.json:1: library tests failed (exit %d)", res.exitCode)];
}

/// Resolves a module name (`engine.math.quat`) or file path (`source/engine/math/quat.d`) to a repo-relative `.d` path.
string resolveTestTarget(string target, string repoRoot) @trusted {
    if (target.length == 0) return "";
    if (target.endsWith(".d")) {
        immutable abs = buildNormalizedPath(repoRoot, target);
        if (exists(abs)) return toRepoRelPath(target, repoRoot);
        if (exists(target)) return toRepoRelPath(target, repoRoot);
        return "";
    }

    immutable rel = target.replace(".", "/");
    immutable direct = buildNormalizedPath("source", rel ~ ".d");
    if (exists(buildNormalizedPath(repoRoot, direct))) return direct;

    immutable pkg = buildNormalizedPath("source", rel, "package.d");
    if (exists(buildNormalizedPath(repoRoot, pkg))) return pkg;

    immutable fromRoot = rel ~ ".d";
    if (exists(buildNormalizedPath(repoRoot, fromRoot))) return fromRoot;

    return "";
}

size_t parsePassedModules(string output) @trusted {
    foreach (line; output.splitLines()) {
        if (auto m = matchFirst(line, passedModulesRe)) {
            try {
                return m[1].to!size_t;
            } catch (Exception) {
                return 0;
            }
        }
    }
    return 0;
}

@("check: parsePassedModules and resolveTestTarget")
@safe unittest {
    assert(parsePassedModules("211 modules passed unittests\n") == 211);
    assert(parsePassedModules("1 modules passed unittests") == 1);
    assert(parsePassedModules("no match") == 0);

    immutable root = findRepoRoot();
    assert(resolveTestTarget("engine.math.quat", root) == "source/engine/math/quat.d");
    assert(resolveTestTarget("source/engine/core/log.d", root) == "source/engine/core/log.d");
    assert(resolveTestTarget("engine.does.not.exist", root) == "");
}
