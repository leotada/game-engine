/// Dawnforge automated static guardrails (`dub run --config=lint`).
///
/// Enforces engine invariants (GC-safe storage, `@safe:`, runtime/editor
/// isolation, C binding style, hotpath allocation, file size caps, docs sync,
/// and meshopt determinism) with zero MCP overhead.
///
/// Usage:
///   dub run --config=lint
///   ./dawnforge-lint [--rule=<id>] [--list-rules] [--quiet|-q] [--json] [--strict]
///
/// Inline suppression:
///   `// lint:allow(<rule-id>): <reason>` (same line, line directly above, or file header)
module tools.lint;

import std.algorithm : canFind, endsWith, sort, startsWith;
import std.array     : appender;
import std.file      : dirEntries, exists, readText, SpanMode;
import std.format    : format;
import std.path      : buildNormalizedPath, relativePath;
import std.regex     : ctRegex, matchFirst;
import std.stdio     : stderr, writeln, writefln;
import std.string    : indexOf, splitLines, strip, toLower;

@safe:

private enum engineRoot = "source/engine";

enum Severity : ubyte {
    error,
    warning,
}

struct Finding {
    string file;
    size_t line;
    string rule;
    Severity severity = Severity.error;
    string message;
}

struct RuleInfo {
    string id;
    string scopeDesc;
    string summary;
}

struct LintOptions {
    string[] onlyRules;
    bool quiet = false;
    bool json = false;
    bool strict = false;
    bool listRules = false;
    bool showHelp = false;
    string parseError;
}

private immutable RuleInfo[] ALL_RULES = [
    RuleInfo("gc-traced-field", "source/engine/**/*.d", "Forbid string/wstring/dstring/delegate fields in engine storage structs"),
    RuleInfo("no-direct-gc-control", "source/engine/**/*.d", "Forbid GC.collect/disable/enable outside engine/core/gc.d"),
];

private immutable stringFieldRe = ctRegex!(
    r"(?:^|\s|;|\{)\s*(?:private|public|package|export|protected)?\s*"
    ~ r"(?:shared\s+|immutable\s+|const\s+)*"
    ~ r"(string|wstring|dstring)\s+\w+\s*[;=]");

private immutable delegateFieldRe = ctRegex!(r"\bdelegate\b");
private immutable structDeclRe = ctRegex!(r"^(?:private|public|package|export)?\s*struct\s+(\w+)");

version (unittest) {
} else {
    int main(string[] args) @trusted {
        auto opts = parseCliArgs(args.length > 1 ? args[1 .. $] : null);
        if (opts.parseError.length > 0) {
            stderr.writefln("lint: %s", opts.parseError);
            return 2;
        }
        if (opts.showHelp) {
            printHelp();
            return 0;
        }
        if (opts.listRules) {
            foreach (r; ALL_RULES)
                writefln("%-24s %s — %s", r.id, r.scopeDesc, r.summary);
            return 0;
        }

        foreach (rid; opts.onlyRules) {
            if (!isKnownRule(rid)) {
                stderr.writefln("lint: unknown rule `%s` (run with --list-rules)", rid);
                return 2;
            }
        }

        import core.time : MonoTime;
        immutable start = MonoTime.currTime;
        auto findings = runAllRules(opts);
        immutable elapsedMs = (MonoTime.currTime - start).total!"msecs";

        size_t errorCount = 0;
        size_t warningCount = 0;
        foreach (f; findings) {
            if (f.severity == Severity.warning && !opts.strict)
                warningCount++;
            else
                errorCount++;
        }
        immutable ok = errorCount == 0;

        if (opts.json) {
            writefln(
                `{"ok":%s,"errors":%s,"warnings":%s,"elapsedMs":%s,"findings":[%s]}`,
                ok ? "true" : "false",
                errorCount,
                warningCount,
                elapsedMs,
                formatFindingsJson(findings),
            );
            return ok ? 0 : 1;
        }

        if (findings.length == 0) {
            if (opts.quiet)
                writefln("lint: ok (0 violations, %sms)", elapsedMs);
            else
                writefln("lint: ok - %s rule(s) clean (%sms)", activeRuleCount(opts), elapsedMs);
            return 0;
        }

        foreach (f; findings) {
            immutable sevTag = (f.severity == Severity.warning && !opts.strict) ? "warning: " : "";
            stderr.writefln("%s:%s: [%s] %s%s", f.file, f.line, f.rule, sevTag, f.message);
        }
        if (!opts.quiet) {
            stderr.writefln("lint: %s error(s), %s warning(s) (%sms)", errorCount, warningCount, elapsedMs);
        }
        return ok ? 0 : 1;
    }
}

LintOptions parseCliArgs(const(string)[] args) pure @safe {
    LintOptions opts;
    foreach (a; args) {
        if (a == "--quiet" || a == "-q") {
            opts.quiet = true;
        } else if (a == "--json") {
            opts.json = true;
        } else if (a == "--strict") {
            opts.strict = true;
        } else if (a == "--list-rules") {
            opts.listRules = true;
        } else if (a == "--help" || a == "-h") {
            opts.showHelp = true;
        } else if (a.startsWith("--rule=")) {
            immutable rid = a["--rule=".length .. $];
            if (rid.length == 0) {
                opts.parseError = "empty value for --rule=";
                return opts;
            }
            opts.onlyRules ~= rid;
        } else {
            opts.parseError = "unknown argument `" ~ a ~ "`";
            return opts;
        }
    }
    return opts;
}

bool isKnownRule(string ruleId) pure nothrow @safe {
    foreach (r; ALL_RULES) {
        if (r.id == ruleId) return true;
    }
    return false;
}

bool isRuleEnabled(const ref LintOptions opts, string ruleId) pure nothrow @safe {
    if (opts.onlyRules.length == 0) return true;
    foreach (r; opts.onlyRules) {
        if (r == ruleId) return true;
    }
    return false;
}

private size_t activeRuleCount(const ref LintOptions opts) pure nothrow @safe {
    return opts.onlyRules.length > 0 ? opts.onlyRules.length : ALL_RULES.length;
}

private void printHelp() @safe {
    writeln(
`dawnforge-lint — automated engine guardrails

Usage:
  dawnforge-lint [--rule=<id>] [--list-rules] [--quiet|-q] [--json] [--strict] [--help]

Flags:
  --rule=<id>   Run only the specified rule (repeatable)
  --list-rules  List all available rule IDs and scopes
  --quiet, -q   Compact 1-line summary on pass; omit summary footer on fail
  --json        Emit machine-readable JSON output
  --strict      Treat warnings as errors (non-zero exit)
  --help, -h    Show this help message`
    );
}

private Finding[] runAllRules(const ref LintOptions opts) @trusted {
    Finding[] findings;

    immutable runGcField = isRuleEnabled(opts, "gc-traced-field");
    immutable runGcCtrl  = isRuleEnabled(opts, "no-direct-gc-control");

    if (runGcField || runGcCtrl) {
        immutable root = buildNormalizedPath(engineRoot);
        foreach (entry; dirEntries(root, "*.d", SpanMode.depth)) {
            immutable rel = normalizeRelPath(relativePath(entry.name));
            immutable text = readText(entry.name);
            auto lines = text.splitLines;

            if (runGcCtrl)
                checkNoDirectGcControl(rel, lines, findings);
            if (runGcField && !isGcStorageAllowlisted(rel))
                checkGcTracedField(rel, lines, findings);
        }
    }

    return findings;
}

// ---------------------------------------------------------------------------
// Shared D source scanning & suppression helpers
// ---------------------------------------------------------------------------

string normalizeRelPath(string p) pure @safe {
    auto buf = appender!string();
    foreach (char c; p) {
        buf.put(c == '\\' ? '/' : c);
    }
    auto s = buf.data;
    if (s.startsWith("./")) s = s[2 .. $];
    return s;
}

/// Strips D comments (`//`, `/* */`, `/+ +/`) and string literals (`"..."`, `` `...` ``)
/// from `line`, updating multi-line comment state.
string stripCommentsAndStrings(string line, ref bool inBlockComment, ref int nestingCommentDepth) pure @safe {
    auto buf = appender!string();
    size_t i = 0;
    immutable n = line.length;

    while (i < n) {
        if (inBlockComment) {
            if (i + 1 < n && line[i] == '*' && line[i + 1] == '/') {
                inBlockComment = false;
                i += 2;
            } else {
                i++;
            }
            continue;
        }
        if (nestingCommentDepth > 0) {
            if (i + 1 < n && line[i] == '/' && line[i + 1] == '+') {
                nestingCommentDepth++;
                i += 2;
            } else if (i + 1 < n && line[i] == '+' && line[i + 1] == '/') {
                nestingCommentDepth--;
                i += 2;
            } else {
                i++;
            }
            continue;
        }

        immutable c = line[i];
        if (c == '/' && i + 1 < n) {
            if (line[i + 1] == '/') {
                break; // rest of line is comment
            } else if (line[i + 1] == '*') {
                inBlockComment = true;
                i += 2;
                continue;
            } else if (line[i + 1] == '+') {
                nestingCommentDepth = 1;
                i += 2;
                continue;
            }
        }

        if (c == '"') {
            buf.put(' ');
            i++;
            while (i < n) {
                if (line[i] == '\\' && i + 1 < n) {
                    i += 2;
                } else if (line[i] == '"') {
                    i++;
                    break;
                } else {
                    i++;
                }
            }
            continue;
        }

        if (c == '`') {
            buf.put(' ');
            i++;
            while (i < n && line[i] != '`') {
                i++;
            }
            if (i < n) i++;
            continue;
        }

        buf.put(c);
        i++;
    }
    return buf.data;
}

/// Returns a mask of lines inside `unittest { ... }`, `version (unittest) { ... }`,
/// or following top-level `version (unittest):`.
bool[] computeUnittestMask(const(string)[] lines) pure @safe {
    auto mask = new bool[lines.length];
    bool inBlockComment = false;
    int nestingDepth = 0;
    bool inUnittest = false;
    bool topLevelUnittestSection = false;
    int absDepth = 0;
    int unittestDepth = 0;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        immutable trimmed = code.strip();
        immutable prevAbs = absDepth;
        foreach (c; code) {
            if (c == '{') absDepth++;
            else if (c == '}') absDepth--;
        }

        if (topLevelUnittestSection) {
            mask[i] = true;
            continue;
        }

        if (!inUnittest && prevAbs == 0 && trimmed.startsWith("version")
            && trimmed.canFind("unittest") && trimmed.endsWith(":")) {
            topLevelUnittestSection = true;
            mask[i] = true;
            continue;
        }

        if (!inUnittest && (trimmed.startsWith("unittest")
                || trimmed.endsWith("unittest")
                || trimmed.canFind(" unittest")
                || (trimmed.startsWith("version") && trimmed.canFind("unittest") && trimmed.canFind("{")))) {
            inUnittest = true;
            unittestDepth = prevAbs;
            mask[i] = true;
            if (absDepth <= unittestDepth && code.canFind('{')) {
                inUnittest = false;
            }
            continue;
        }

        if (inUnittest) {
            mask[i] = true;
            if (absDepth <= unittestDepth)
                inUnittest = false;
        }
    }
    return mask;
}

/// Matches `// lint:allow(<ruleId>): <non-empty reason>` in a line.
bool lineHasAllow(string line, string ruleId) pure @safe {
    immutable needle = "lint:allow(" ~ ruleId ~ "):";
    immutable idx = line.indexOf(needle);
    if (idx < 0) return false;
    immutable reason = line[idx + needle.length .. $].strip();
    return reason.length > 0;
}

/// Checks for `// lint:allow(<ruleId>): <reason>` on `lineIdx`, directly above `lineIdx`
/// (across consecutive comment lines), or in the file's top comment/header block.
bool hasInlineAllow(const(string)[] lines, size_t lineIdx, string ruleId) pure @safe {
    if (lineIdx < lines.length && lineHasAllow(lines[lineIdx], ruleId))
        return true;

    // Walk consecutive comment lines directly above `lineIdx`
    size_t k = lineIdx;
    while (k > 0) {
        k--;
        immutable t = lines[k].strip();
        if (t.startsWith("//")) {
            if (lineHasAllow(t, ruleId)) return true;
        } else {
            break;
        }
    }

    return hasFileAllow(lines, ruleId);
}

/// Checks if the file header (before any `import` or code declaration)
/// contains `// lint:allow(<ruleId>): <reason>`.
bool hasFileAllow(const(string)[] lines, string ruleId) pure @safe {
    bool inBlock = false;
    foreach (rawLine; lines) {
        immutable t = rawLine.strip();
        if (t.length == 0) continue;
        if (inBlock) {
            if (lineHasAllow(t, ruleId)) return true;
            if (t.canFind("*/")) inBlock = false;
            continue;
        }
        if (t.startsWith("/*")) {
            if (lineHasAllow(t, ruleId)) return true;
            if (!t.canFind("*/")) inBlock = true;
            continue;
        }
        if (t.startsWith("//")) {
            if (lineHasAllow(t, ruleId)) return true;
            continue;
        }
        if (t.startsWith("module ")) continue;
        break;
    }
    return false;
}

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
                if (cast(ubyte) c < 0x20)
                    buf.put(format(`\u%04x`, cast(uint) c));
                else
                    buf.put(c);
                break;
        }
    }
    return buf.data;
}

private string formatFindingsJson(const(Finding)[] findings) pure @safe {
    auto buf = appender!string();
    foreach (i, f; findings) {
        if (i > 0) buf.put(',');
        buf.put(format(
            `{"file":"%s","line":%s,"rule":"%s","severity":"%s","message":"%s"}`,
            jsonEscape(f.file),
            f.line,
            jsonEscape(f.rule),
            f.severity == Severity.warning ? "warning" : "error",
            jsonEscape(f.message),
        ));
    }
    return buf.data;
}

// ---------------------------------------------------------------------------
// Rule 1 & 2: GC-safe storage & direct GC control
// ---------------------------------------------------------------------------

bool isGcStorageAllowlisted(string rel) pure @safe {
    return rel.canFind("/jph/") || rel.startsWith("jph/")
        || rel.canFind("/assets/")
        || rel.canFind("/hotreload/")
        || rel.canFind("/project/")
        || rel.canFind("scene_file.d")
        || rel.canFind("scene_kdl.d")
        || rel.canFind("kdl.d")
        || rel.canFind("reflect/schema.d")
        || rel.canFind("chunk_binary.d")
        || rel.canFind("chunk_components.d")
        || rel.canFind("scene_load.d")
        || rel.canFind("animation/clip.d")
        || rel.canFind("animation/gltf_skin.d")
        || rel.canFind("animation/track.d")
        || rel.canFind("animation/io/archive.d")
        || rel.canFind("animation/io/archive_writer.d")
        || rel.canFind("animation/offline/")
        || rel.canFind("animation/testing.d")
        || rel.canFind("attrs.d");
}

void checkNoDirectGcControl(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    if (rel.canFind("engine/core/gc.d"))
        return;

    auto utMask = computeUnittestMask(lines);
    bool inBlockComment = false;
    int nestingDepth = 0;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        if (utMask[i]) continue;

        immutable trimmed = code.strip();
        if (trimmed.canFind("GC.collect(") || trimmed.canFind("GC.disable(") || trimmed.canFind("GC.enable(")) {
            if (!hasInlineAllow(lines, i, "no-direct-gc-control")) {
                findings ~= Finding(
                    rel, i + 1, "no-direct-gc-control", Severity.error,
                    "direct GC control call (GC.collect/disable/enable) is forbidden in engine — use engine.core.gc (gcDefragment / gcStepFrameSlack)",
                );
            }
        }
    }
}

void checkGcTracedField(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    auto utMask = computeUnittestMask(lines);
    bool inBlockComment = false;
    int nestingDepth = 0;

    bool inStruct = false;
    string structName;
    int braceDepth = 0;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        if (utMask[i]) continue;

        immutable ln = i + 1;
        immutable trimmed = code.strip();

        if (!inStruct) {
            auto m = matchFirst(trimmed, structDeclRe);
            if (!m) continue;

            inStruct = true;
            structName = m[1];
            braceDepth = 0;
            foreach (c; code) {
                if (c == '{') braceDepth++;
                else if (c == '}') braceDepth--;
            }
            if (braceDepth <= 0 && code.canFind('{')) {
                checkFieldLine(code, lines, i, rel, ln, structName, findings);
                inStruct = false;
            }
            continue;
        }

        foreach (c; code) {
            if (c == '{') braceDepth++;
            else if (c == '}') braceDepth--;
        }

        if (braceDepth <= 0) {
            inStruct = false;
            continue;
        }
        if (braceDepth != 1) continue;
        if (trimmed.length == 0) continue;

        if (trimmed.startsWith("this(") || trimmed.startsWith("~this")
            || trimmed.startsWith("static ") || trimmed.startsWith("enum ")
            || trimmed.startsWith("alias ") || trimmed.startsWith("import ")
            || trimmed.startsWith("invariant"))
            continue;

        immutable paren = cast(ptrdiff_t) trimmed.indexOf('(');
        immutable eq = cast(ptrdiff_t) trimmed.indexOf('=');
        if (paren >= 0 && (eq < 0 || paren < eq))
            continue;

        checkFieldLine(code, lines, i, rel, ln, structName, findings);
    }
}

private void checkFieldLine(string code, const(string)[] lines, size_t lineIdx,
                            string rel, size_t ln, string structName,
                            ref Finding[] findings) @trusted {
    if (structName != "GameConfig" && (matchFirst(code, stringFieldRe) || matchFirst(code, delegateFieldRe))) {
        if (!hasInlineAllow(lines, lineIdx, "gc-traced-field")) {
            findings ~= Finding(
                rel, ln, "gc-traced-field", Severity.error,
                format("struct '%s' has GC-traced field — use StringId / Handle!T / fixed buffers (see docs/gc-policy.md)", structName),
            );
        }
    }
}

// ---------------------------------------------------------------------------
// Self-tests
// ---------------------------------------------------------------------------

@("lint: CLI arg parsing and rule lookup")
@safe unittest {
    auto o = parseCliArgs(["--rule=gc-traced-field", "--quiet", "--json", "--strict"]);
    assert(o.parseError.length == 0);
    assert(o.onlyRules == ["gc-traced-field"]);
    assert(o.quiet && o.json && o.strict);
    assert(isKnownRule("gc-traced-field"));
    assert(!isKnownRule("nonexistent-rule"));

    auto bad = parseCliArgs(["--bogus"]);
    assert(bad.parseError.length > 0);
}

@("lint: gc-traced-field and no-direct-gc-control respect unittests and lint:allow")
@safe unittest {
    Finding[] f;
    checkGcTracedField("source/engine/foo.d", [
        "struct Bad { string name; }",
        "// lint:allow(gc-traced-field): test exemption",
        "struct Allowed { string name; }",
        "unittest {",
        "    struct TestOnly { string name; }",
        "}",
    ], f);
    assert(f.length == 1);
    assert(f[0].line == 1);
    assert(f[0].rule == "gc-traced-field");

    Finding[] f2;
    checkNoDirectGcControl("source/engine/foo.d", [
        "// GC.collect();",
        "void bad() { GC.collect(); }",
        "void ok() { GC.disable(); } // lint:allow(no-direct-gc-control): test",
    ], f2);
    assert(f2.length == 1);
    assert(f2[0].line == 2);
    assert(f2[0].rule == "no-direct-gc-control");
}
