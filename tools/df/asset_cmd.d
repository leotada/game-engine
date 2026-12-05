/// Asset presets catalog & headless Blender runner (`df asset ...`).
module tools.df.asset_cmd;

import std.algorithm : startsWith;
import std.array : appender;
import std.file : exists;
import std.format : format, formattedWrite;
import std.path : absolutePath, buildNormalizedPath, isAbsolute;
import std.process : environment;
import std.stdio : stderr, write, writeln;
import std.string : join, splitLines, strip;

import engine.graphics.material_presets : allMaterialPresets;
import engine.scene.lighting_presets : allLightingPresets;
import tools.df.util : findRepoRoot, formatElapsed, jsonEscape, resolveCommandWorkDir, runProcess;

@safe:

/// Entry point for `df asset <subcommand> ...`.
int runAssetCommand(const(string)[] args) @trusted {
    if (args.length == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help") {
        printAssetHelp();
        return 0;
    }

    immutable sub = args[0];
    const(string)[] rest = args.length > 1 ? args[1 .. $] : [];

    switch (sub) {
        case "presets":
            return cmdPresets(rest);
        case "blender":
            return cmdBlender(rest);
        default:
            stderr.writefln("df asset: unknown subcommand `%s` (run `df asset help`)", sub);
            return 2;
    }
}

private void printAssetHelp() @safe {
    writeln(
`df asset — procedural presets catalog & headless Blender runner

Usage:
  df asset presets [--materials|--lighting|--shapes] [--json]
      List built-in OpenPBR material presets, lighting presets, and arch shapes.
  df asset blender <script.py> [--blend=<file.blend>] [--factory-startup] [--blender=<bin>] [--dry-run] [-- <args...>]
      Run a Blender Python script headlessly (--background --python ...).`
    );
}

private int cmdPresets(const(string)[] args) @trusted {
    bool onlyMaterials = false;
    bool onlyLighting = false;
    bool onlyShapes = false;
    bool jsonOut = false;

    foreach (a; args) {
        if (a == "-h" || a == "--help" || a == "help") {
            printAssetHelp();
            return 0;
        } else if (a == "--materials") {
            onlyMaterials = true;
        } else if (a == "--lighting") {
            onlyLighting = true;
        } else if (a == "--shapes") {
            onlyShapes = true;
        } else if (a == "--json") {
            jsonOut = true;
        } else {
            stderr.writefln("df asset presets: unknown flag `%s`", a);
            return 2;
        }
    }

    immutable bool showAll = !onlyMaterials && !onlyLighting && !onlyShapes;
    immutable bool showMaterials = showAll || onlyMaterials;
    immutable bool showLighting = showAll || onlyLighting;
    immutable bool showShapes = showAll || onlyShapes;

    if (jsonOut) {
        write(formatPresetsJson(showMaterials, showLighting, showShapes));
        return 0;
    }

    write(formatPresetsText(showMaterials, showLighting, showShapes));
    return 0;
}

private struct ShapeCatalogEntry {
    string name;
    string signature;
}

private immutable ShapeCatalogEntry[6] archShapeCatalog = [
    ShapeCatalogEntry("beveledBox", "size=(sx,sy,sz) bevel=0.03"),
    ShapeCatalogEntry("ramp",       "width=2 height=1 length=3"),
    ShapeCatalogEntry("stairs",     "width=2 height=2 depth=3 steps=8"),
    ShapeCatalogEntry("pillar",     "radius=0.35 height=3 segments=16 capHeight=0.15"),
    ShapeCatalogEntry("arch",       "span=2.4 height=3.2 depth=0.6 thickness=0.35 segments=12"),
    ShapeCatalogEntry("hollowRoom", "innerSize=(8,4,8) wallThickness=0.25 doorWidth=1.4 doorHeight=2.4"),
];

package string formatPresetsText(bool showMaterials, bool showLighting, bool showShapes) @safe {
    auto buf = appender!string();

    if (showMaterials) {
        immutable mats = allMaterialPresets();
        formattedWrite(buf, "materials (%s):", mats.length);
        foreach (i, ref m; mats) {
            buf.put(i == 0 ? " " : ", ");
            buf.put(m.name());
        }
        buf.put("\n");
    }

    if (showLighting) {
        immutable lights = allLightingPresets();
        formattedWrite(buf, "lighting (%s):", lights.length);
        foreach (i, ref l; lights) {
            buf.put(i == 0 ? " " : ", ");
            buf.put(l.name());
        }
        buf.put("\n");
    }

    if (showShapes) {
        formattedWrite(buf, "shapes (%s):\n", archShapeCatalog.length);
        foreach (ref s; archShapeCatalog) {
            formattedWrite(buf, "  %s(%s)\n", s.name, s.signature);
        }
    }

    return buf.data;
}

package string formatPresetsJson(bool showMaterials, bool showLighting, bool showShapes) @safe {
    auto buf = appender!string();
    buf.put("{");
    bool needComma = false;

    if (showMaterials) {
        buf.put(`"materials":[`);
        foreach (i, ref m; allMaterialPresets()) {
            if (i > 0) buf.put(",");
            formattedWrite(buf, `{"name":"%s","summary":"%s","metalness":%.2f,"roughness":%.2f}`,
                jsonEscape(m.name().idup), jsonEscape(m.summary().idup),
                m.params.baseMetalness, m.params.specularRoughness);
        }
        buf.put("]");
        needComma = true;
    }

    if (showLighting) {
        if (needComma) buf.put(",");
        buf.put(`"lighting":[`);
        foreach (i, ref l; allLightingPresets()) {
            if (i > 0) buf.put(",");
            formattedWrite(buf, `{"name":"%s","summary":"%s","iblIntensity":%.2f,"fog":%s}`,
                jsonEscape(l.name().idup), jsonEscape(l.summary().idup),
                l.preset.iblIntensity, l.preset.fog.enabled ? "true" : "false");
        }
        buf.put("]");
        needComma = true;
    }

    if (showShapes) {
        if (needComma) buf.put(",");
        buf.put(`"shapes":[`);
        foreach (i, ref s; archShapeCatalog) {
            if (i > 0) buf.put(",");
            formattedWrite(buf, `{"name":"%s","params":"%s"}`,
                jsonEscape(s.name), jsonEscape(s.signature));
        }
        buf.put("]");
    }

    buf.put("}\n");
    return buf.data;
}

private int cmdBlender(const(string)[] args) @trusted {
    if (args.length == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help") {
        printAssetHelp();
        return 0;
    }

    string scriptPath;
    string blendFile;
    string blenderOverride;
    bool factoryStartup = false;
    bool dryRun = false;
    string[] scriptArgs;

    bool afterDashDash = false;
    foreach (a; args) {
        if (afterDashDash) {
            scriptArgs ~= a;
            continue;
        }
        if (a == "--") {
            afterDashDash = true;
        } else if (a == "--factory-startup") {
            factoryStartup = true;
        } else if (a == "--dry-run") {
            dryRun = true;
        } else if (a.startsWith("--blend=")) {
            blendFile = a[8 .. $];
        } else if (a.startsWith("--blender=")) {
            blenderOverride = a[10 .. $];
        } else if (a == "-h" || a == "--help") {
            printAssetHelp();
            return 0;
        } else if (a.startsWith("-")) {
            stderr.writefln("df asset blender: unknown flag `%s` (pass script args after `--`)", a);
            return 2;
        } else if (scriptPath.length == 0) {
            scriptPath = a;
        } else {
            stderr.writefln("df asset blender: unexpected argument `%s` (pass script args after `--`)", a);
            return 2;
        }
    }

    if (scriptPath.length == 0) {
        stderr.writeln("df asset blender: missing <script.py>");
        return 2;
    }

    immutable repoRoot = findRepoRoot();
    immutable resolvedScript = resolveRepoPath(scriptPath, repoRoot);
    if (!exists(resolvedScript)) {
        stderr.writefln("%s:1: [io] script not found", scriptPath);
        return 2;
    }

    string[] cmd = resolveBlenderCommand(blenderOverride, dryRun);
    if (cmd.length == 0) {
        stderr.writeln("df asset blender: no blender binary found (set --blender=<path> or $DF_BLENDER)");
        return 2;
    }

    cmd ~= "--background";
    if (blendFile.length > 0) {
        immutable resolvedBlend = resolveRepoPath(blendFile, repoRoot);
        if (!exists(resolvedBlend)) {
            stderr.writefln("%s:1: [io] blend file not found", blendFile);
            return 2;
        }
        cmd ~= resolvedBlend;
    } else if (factoryStartup || blendFile.length == 0) {
        cmd ~= "--factory-startup";
    }
    cmd ~= ["--python", resolvedScript, "--python-exit-code", "1"];
    if (scriptArgs.length > 0) {
        cmd ~= "--";
        cmd ~= scriptArgs;
    }

    if (dryRun) {
        writeln(cmd.join(" "));
        return 0;
    }

    auto res = runProcess(cmd, null, resolveCommandWorkDir(repoRoot));
    if (res.exitCode != 0) {
        if (res.stdoutText.length > 0) stderr.write(res.stdoutText);
        if (res.stderrText.length > 0) stderr.write(res.stderrText);
        return res.exitCode == 2 ? 2 : 1;
    }

    stderr.writefln("ok: blender %s (%s)", scriptPath, formatElapsed(res.elapsedMs));
    return 0;
}

private string resolveRepoPath(string p, string repoRoot) @trusted {
    if (isAbsolute(p))
        return p;
    if (exists(p))
        return absolutePath(p);
    return buildNormalizedPath(repoRoot, p);
}

private string[] resolveBlenderCommand(string overrideBin, bool allowFallbackName) @trusted {
    if (overrideBin.length > 0)
        return [overrideBin];

    immutable envBin = environment.get("DF_BLENDER", environment.get("BLENDER", ""));
    if (envBin.length > 0)
        return [envBin];

    auto whichRes = runProcess(["which", "blender"]);
    if (whichRes.exitCode == 0 && whichRes.stdoutText.strip().length > 0)
        return [whichRes.stdoutText.strip()];

    auto flatpakRes = runProcess(["flatpak", "info", "org.blender.Blender"]);
    if (flatpakRes.exitCode == 0)
        return ["flatpak", "run", "org.blender.Blender"];

    return allowFallbackName ? ["blender"] : null;
}

@("asset_cmd: presets text and json, help, and blender dry-run")
@trusted unittest {
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    immutable txt = formatPresetsText(true, true, true);
    assert(txt.canFind("materials (24):"));
    assert(txt.canFind("brushed_steel"));
    assert(txt.canFind("lighting (5):"));
    assert(txt.canFind("golden_hour"));
    assert(txt.canFind("shapes (6):"));
    assert(txt.canFind("hollowRoom"));

    immutable js = formatPresetsJson(true, true, true);
    auto parsed = parseJSON(js);
    assert("materials" in parsed);
    assert("lighting" in parsed);
    assert("shapes" in parsed);
    assert(parsed["materials"].array.length == 24);
    assert(parsed["lighting"].array.length == 5);
    assert(parsed["shapes"].array.length == 6);

    assert(runAssetCommand(["help"]) == 0);
    assert(runAssetCommand(["presets", "--materials"]) == 0);
    assert(runAssetCommand(["blender", "tools/blender_export_scene.py", "--dry-run", "--", "--build-test-level"]) == 0);
    assert(runAssetCommand(["blender", "does_not_exist.py"]) == 2);
}
