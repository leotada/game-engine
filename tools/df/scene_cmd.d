/// Scene validation, formatting, and reflection schema CLI (`df scene ...`).
module tools.df.scene_cmd;

import core.time : MonoTime;
import std.algorithm : startsWith;
import std.conv : to;
import std.file : exists, readText, write;
import std.format : format;
import std.stdio : stderr, writeln, writefln;
import std.string : splitLines, strip;

import engine.core.strings : StringTable;
import engine.reflect.descriptor : TypeRegistry;
import engine.reflect.schema :
    appendRegistrySchemas, formatSchemaReference, SchemaTable, schemaTableToJson;
import engine.runtime.components : Camera3D, ReflectionProbe, SourceOrigin;
import engine.scene.kdl : SourceSpan;
import engine.scene.scene_file :
    buildSceneBuiltinSchema, loadSceneFileWithSpans, SceneValidationIssue,
    validateScene;
import engine.scene.scene_kdl : sceneToKdl;
import tools.df.util : formatElapsed, jsonEscape;

@safe:

/// Entry point for `df scene <subcommand> ...`.
int runSceneCommand(const(string)[] args) @trusted {
    if (args.length == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h") {
        printSceneHelp();
        return 0;
    }

    immutable sub = args[0];
    const(string)[] rest = args.length > 1 ? args[1 .. $] : [];

    switch (sub) {
        case "validate":
            return cmdValidate(rest);
        case "fmt":
            return cmdFmt(rest);
        case "schema":
            return cmdSchema(rest);
        default:
            stderr.writefln("df scene: unknown subcommand `%s` (run `df scene help`)", sub);
            return 2;
    }
}

private void printSceneHelp() {
    writeln(
`df scene — KDL scene (*.dfscene) validation, formatting & schema

Usage:
  df scene validate <path> [--no-assets] [--json]
      Validate syntax, node/property names, reflection @range/@choices, and asset paths.
  df scene fmt <path> [--check] [--stdout]
      Format a *.dfscene file canonically (omitting defaults).
  df scene schema [component] [--json]
      Print concise KDL grammar and reflected component/field schema.`
    );
}

private SchemaTable buildFullSceneSchema() {
    auto schema = buildSceneBuiltinSchema();
    StringTable strings;
    TypeRegistry reg;
    reg.register!Camera3D(strings);
    reg.register!ReflectionProbe(strings);
    reg.register!SourceOrigin(strings);
    appendRegistrySchemas(schema, reg, strings);
    return schema;
}

private int cmdValidate(const(string)[] args) @trusted {
    string path;
    bool checkAssets = true;
    bool jsonOut = false;

    foreach (a; args) {
        if (a == "--no-assets")
            checkAssets = false;
        else if (a == "--json")
            jsonOut = true;
        else if (a.startsWith("-")) {
            stderr.writefln("df scene validate: unknown flag `%s`", a);
            return 2;
        } else if (path.length == 0) {
            path = a;
        } else {
            stderr.writefln("df scene validate: unexpected argument `%s`", a);
            return 2;
        }
    }

    if (path.length == 0) {
        stderr.writeln("df scene validate: missing <path>");
        return 2;
    }
    if (!exists(path)) {
        stderr.writefln("%s:1:1: [io] file not found", path);
        return 1;
    }

    immutable start = MonoTime.currTime;
    auto parsed = loadSceneFileWithSpans(path);
    const schema = buildFullSceneSchema();
    auto val = validateScene(parsed.scene, checkAssets, &parsed.spans, &schema);

    SceneValidationIssue[] allErrors = parsed.parseErrors ~ val.errors;
    immutable elapsedMs = (MonoTime.currTime - start).total!"msecs";
    immutable ok = allErrors.length == 0;

    if (jsonOut) {
        writefln(
            `{"ok":%s,"path":"%s","entities":%s,"errors":%s,"warnings":%s,"elapsed":"%s","issues":[%s]}`,
            ok ? "true" : "false",
            jsonEscape(path),
            parsed.scene.entities.length,
            allErrors.length,
            val.warnings.length,
            jsonEscape(formatElapsed(elapsedMs)),
            formatJsonIssues(path, allErrors, val.warnings),
        );
        return ok ? 0 : 1;
    }

    if (ok) {
        writefln("ok: %s (%s entities, 0 errors, %s warnings, %s)",
            path, parsed.scene.entities.length, val.warnings.length, formatElapsed(elapsedMs));
        foreach (ref w; val.warnings)
            writeln("warn: ", formatIssueLine(path, w));
        return 0;
    }

    foreach (ref e; allErrors)
        stderr.writeln(formatIssueLine(path, e));
    return 1;
}

private int cmdFmt(const(string)[] args) @trusted {
    string path;
    bool checkOnly = false;
    bool toStdout = false;

    foreach (a; args) {
        if (a == "--check")
            checkOnly = true;
        else if (a == "--stdout")
            toStdout = true;
        else if (a.startsWith("-")) {
            stderr.writefln("df scene fmt: unknown flag `%s`", a);
            return 2;
        } else if (path.length == 0) {
            path = a;
        } else {
            stderr.writefln("df scene fmt: unexpected argument `%s`", a);
            return 2;
        }
    }

    if (path.length == 0) {
        stderr.writeln("df scene fmt: missing <path>");
        return 2;
    }
    if (!exists(path)) {
        stderr.writefln("%s:1:1: [io] file not found", path);
        return 1;
    }

    immutable raw = readText(path);
    auto parsed = loadSceneFileWithSpans(path);
    if (!parsed.ok) {
        foreach (ref e; parsed.parseErrors)
            stderr.writeln(formatIssueLine(path, e));
        return 1;
    }

    string headerComment;
    foreach (line; raw.splitLines) {
        immutable s = line.strip();
        if (s.length == 0)
            continue;
        if (s.startsWith("//")) {
            headerComment = s.length > 2 ? s[2 .. $].strip() : "";
            break;
        }
        break;
    }

    immutable formatted = sceneToKdl(parsed.scene, headerComment);

    if (toStdout) {
        writeStdout(formatted);
        return 0;
    }
    if (checkOnly) {
        if (raw != formatted) {
            stderr.writefln("%s:1:1: [format] file is not canonically formatted", path);
            return 1;
        }
        writefln("ok: %s (formatted)", path);
        return 0;
    }

    write(path, formatted);
    writefln("ok: %s (formatted, %s bytes)", path, formatted.length);
    return 0;
}

private int cmdSchema(const(string)[] args) @trusted {
    string filter;
    bool jsonOut = false;

    foreach (a; args) {
        if (a == "--json")
            jsonOut = true;
        else if (a.startsWith("-")) {
            stderr.writefln("df scene schema: unknown flag `%s`", a);
            return 2;
        } else if (filter.length == 0) {
            filter = a;
        } else {
            stderr.writefln("df scene schema: unexpected argument `%s`", a);
            return 2;
        }
    }

    const schema = buildFullSceneSchema();
    if (jsonOut) {
        writeln(schemaTableToJson(schema));
    } else {
        writeStdout(formatSchemaReference(schema, filter));
    }
    return 0;
}

private void writeStdout(string text) @trusted {
    import std.stdio : stdout;
    stdout.write(text);
}

private string formatIssueLine(string path, const ref SceneValidationIssue issue) {
    immutable loc = issue.span.valid()
        ? format("%s:%s:%s", path, issue.span.line, issue.span.col)
        : format("%s:1:1", path);
    return format("%s: [%s] %s", loc, issue.code.to!string, issue.message);
}

private string formatJsonIssues(
    string path,
    const(SceneValidationIssue)[] errors,
    const(SceneValidationIssue)[] warnings
) {
    string outStr;
    bool first = true;
    void appendIssue(string severity, const ref SceneValidationIssue i) {
        if (!first) outStr ~= ",";
        first = false;
        outStr ~= format(
            `{"severity":"%s","code":"%s","line":%s,"col":%s,"entityId":%s,"message":"%s"}`,
            severity,
            jsonEscape(i.code.to!string),
            i.span.line,
            i.span.col,
            i.entityId,
            jsonEscape(i.message),
        );
    }
    foreach (ref e; errors) appendIssue("error", e);
    foreach (ref w; warnings) appendIssue("warning", w);
    return outStr;
}

@("df.sceneCmd.validateAndFmt") unittest {
    immutable good =
`scene "test"

entity "Box" pos=(0, 1, 0) {
    cube
    material specularRoughness=0.5
}
`;
    auto res = loadSceneFileWithSpans("assets/scenes/arena_01.dfscene");
    assert(res.ok);
    const schema = buildFullSceneSchema();
    auto v = validateScene(res.scene, true, &res.spans, &schema);
    assert(v.ok);

    import engine.scene.scene_kdl : parseSceneKdlWithSpans;
    auto parsed = parseSceneKdlWithSpans(good, "mem.dfscene");
    assert(parsed.ok);
    assert(validateScene(parsed.scene, false, &parsed.spans, &schema).ok);
}
