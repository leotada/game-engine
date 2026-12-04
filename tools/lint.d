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
    RuleInfo("missing-safe", "source/engine/**/*.d", "Require top-level @safe: before first declaration"),
    RuleInfo("no-editor-in-runtime", "source/engine/** (excl. editor/), tools/player/**, examples/**", "Forbid import engine.editor outside editor code"),
    RuleInfo("binding-const-ptr", "source/bindings/**/*.d", "Forbid C-style `const*` and warn on extern(C) function pointers missing nothrow @nogc"),
    RuleInfo("no-format-in-hotpath", "source/engine/**/*.d (excl. load-time allowlist)", "Forbid std.format / format() in engine hotpaths (use FrameArena.fmt())"),
    RuleInfo("max-file-lines", "source/engine/**/*.d", "Cap engine files at 650 lines (or shrinking LEGACY_LINE_LIMITS entry)"),
    RuleInfo("docs-catalog-sync", "docs/*.md vs docs/README.md", "Require every doc in docs/README.md and matching plan-*.md status rows"),
    RuleInfo("meshopt-no-std-math", "source/engine/meshopt/**/*.d", "Forbid std.math and std.algorithm.sort in meshopt (bit-exactness)"),
];

private immutable stringFieldRe = ctRegex!(
    r"(?:^|\s|;|\{)\s*(?:private|public|package|export|protected)?\s*"
    ~ r"(?:shared\s+|immutable\s+|const\s+)*"
    ~ r"(string|wstring|dstring)\s+\w+\s*[;=]");

private immutable delegateFieldRe = ctRegex!(r"\bdelegate\b");
private immutable structDeclRe = ctRegex!(r"^(?:private|public|package|export)?\s*struct\s+(\w+)");
private immutable constPtrRe = ctRegex!(r"\bconst\s*\*");
private immutable editorImportRe = ctRegex!(r"\bimport\b[^;]*\bengine\.editor\b");
private immutable stdMathImportRe = ctRegex!(r"\bimport\b[^;]*\bstd\.math\b");
private immutable stdAlgoSortImportRe = ctRegex!(r"\bimport\b[^;]*\bstd\.algorithm(?:\.sorting|\.sort\b|[^;]*\bsort\b)");
private immutable stdFormatImportRe = ctRegex!(r"\bimport\b[^;]*\bstd\.format\b");
private immutable formatCallRe = ctRegex!(r"(?<![.\w])format\s*[!(]");
private immutable statusHeaderRe = ctRegex!(r"^>\s*\*\*Status:?\s*(?:\*\*)?\s*(.+)$");
private immutable aiPhaseTokenRe = ctRegex!(r"\b(AI-\d+)\b");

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

    immutable runGcField   = isRuleEnabled(opts, "gc-traced-field");
    immutable runGcCtrl    = isRuleEnabled(opts, "no-direct-gc-control");
    immutable runMissSafe  = isRuleEnabled(opts, "missing-safe");
    immutable runNoEditor  = isRuleEnabled(opts, "no-editor-in-runtime");
    immutable runBinding   = isRuleEnabled(opts, "binding-const-ptr");
    immutable runHotFmt    = isRuleEnabled(opts, "no-format-in-hotpath");
    immutable runMaxLines  = isRuleEnabled(opts, "max-file-lines");
    immutable runDocsSync  = isRuleEnabled(opts, "docs-catalog-sync");
    immutable runMeshopt   = isRuleEnabled(opts, "meshopt-no-std-math");

    if (runGcField || runGcCtrl || runMissSafe || runNoEditor || runHotFmt || runMaxLines || runMeshopt) {
        immutable root = buildNormalizedPath(engineRoot);
        foreach (entry; dirEntries(root, "*.d", SpanMode.depth)) {
            immutable rel = normalizeRelPath(relativePath(entry.name));
            immutable text = readText(entry.name);
            auto lines = text.splitLines;

            if (runGcCtrl)
                checkNoDirectGcControl(rel, lines, findings);
            if (runGcField && !isGcStorageAllowlisted(rel))
                checkGcTracedField(rel, lines, findings);
            if (runMissSafe)
                checkMissingSafe(rel, lines, findings);
            if (runNoEditor && !rel.startsWith("source/engine/editor/"))
                checkNoEditorInRuntime(rel, lines, findings);
            if (runHotFmt && !isHotpathFormatAllowlisted(rel))
                checkNoFormatInHotpath(rel, lines, findings);
            if (runMaxLines)
                checkMaxFileLines(rel, lines, findings);
            if (runMeshopt && rel.startsWith("source/engine/meshopt/"))
                checkMeshoptNoStdMath(rel, lines, findings);
        }
    }

    if (runNoEditor) {
        foreach (dir; ["tools/player", "examples"]) {
            if (!exists(dir)) continue;
            foreach (entry; dirEntries(buildNormalizedPath(dir), "*.d", SpanMode.depth)) {
                immutable rel = normalizeRelPath(relativePath(entry.name));
                auto lines = readText(entry.name).splitLines;
                checkNoEditorInRuntime(rel, lines, findings);
            }
        }
    }

    if (runBinding && exists("source/bindings")) {
        foreach (entry; dirEntries(buildNormalizedPath("source/bindings"), "*.d", SpanMode.depth)) {
            immutable rel = normalizeRelPath(relativePath(entry.name));
            auto lines = readText(entry.name).splitLines;
            checkBindingConstPtr(rel, lines, findings);
        }
    }

    if (runDocsSync && exists("docs")) {
        checkDocsCatalogSync("docs", findings);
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
    if (!inBlockComment && nestingCommentDepth == 0
        && !line.canFind('/') && !line.canFind('"') && !line.canFind('`')) {
        return line;
    }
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
        || rel.canFind("scene/file/")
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
// Rule 3: missing-safe (`source/engine/**/*.d`)
// ---------------------------------------------------------------------------

private bool isSafeLabelLine(string trimmedCode) pure @safe {
    if (!trimmedCode.endsWith(":")) return false;
    return trimmedCode.canFind("@safe");
}

private bool isModuleOrImportOrVersionLine(string trimmedCode) pure @safe {
    return trimmedCode.length == 0
        || trimmedCode == "{" || trimmedCode == "}"
        || trimmedCode.startsWith("module ")
        || trimmedCode.startsWith("import ")
        || trimmedCode.startsWith("public import ")
        || trimmedCode.startsWith("static import ")
        || trimmedCode.startsWith("version ")
        || trimmedCode.startsWith("version(")
        || trimmedCode.startsWith("} else");
}

void checkMissingSafe(string rel, const(string)[] lines, ref Finding[] findings) @safe {
    if (hasFileAllow(lines, "missing-safe"))
        return;

    bool inBlockComment = false;
    int nestingDepth = 0;
    int braceDepth = 0;
    bool seenSafeLabel = false;
    bool inImport = false;
    size_t firstDeclLine = 0;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        immutable trimmed = code.strip();
        immutable prevDepth = braceDepth;
        foreach (c; code) {
            if (c == '{') braceDepth++;
            else if (c == '}') braceDepth--;
        }

        if (trimmed.length == 0) continue;

        if (inImport) {
            if (trimmed.canFind(";")) inImport = false;
            continue;
        }

        if (prevDepth == 0 && isSafeLabelLine(trimmed)) {
            seenSafeLabel = true;
            return;
        }

        if (trimmed.startsWith("import ") || trimmed.startsWith("public import ")
            || trimmed.startsWith("static import ")) {
            if (!trimmed.canFind(";")) inImport = true;
            continue;
        }

        if (isModuleOrImportOrVersionLine(trimmed))
            continue;

        if (firstDeclLine == 0 && prevDepth == 0) {
            // Check if this is a top-level attribute label without @safe (e.g. `nothrow:` or `@nogc:`)
            if (trimmed.endsWith(":") && !trimmed.canFind("(") && !trimmed.canFind("{"))
                continue;
            firstDeclLine = i + 1;
            if (!seenSafeLabel && !hasInlineAllow(lines, i, "missing-safe")) {
                findings ~= Finding(
                    rel, firstDeclLine, "missing-safe", Severity.error,
                    "module must declare top-level `@safe:` before first declaration",
                );
            }
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// Rule 4: no-editor-in-runtime
// ---------------------------------------------------------------------------

void checkNoEditorInRuntime(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    bool inBlockComment = false;
    int nestingDepth = 0;
    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        if (code.length == 0) continue;
        if (matchFirst(code, editorImportRe)) {
            if (!hasInlineAllow(lines, i, "no-editor-in-runtime")) {
                findings ~= Finding(
                    rel, i + 1, "no-editor-in-runtime", Severity.error,
                    "importing `engine.editor` is forbidden outside `source/engine/editor/`",
                );
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Rule 5: binding-const-ptr (`source/bindings/**/*.d`)
// ---------------------------------------------------------------------------

void checkBindingConstPtr(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    bool inBlockComment = false;
    int nestingDepth = 0;
    bool fileNothrow = false;
    bool fileNogc = false;
    int braceDepth = 0;
    int blockNothrowDepth = -1;
    int blockNogcDepth = -1;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        immutable trimmed = code.strip();
        immutable prevDepth = braceDepth;

        // Track top-level `nothrow:` / `@nogc:` and scoped `extern (C) nothrow @nogc {`
        if (prevDepth == 0 && trimmed.endsWith(":")) {
            if (trimmed.canFind("nothrow")) fileNothrow = true;
            if (trimmed.canFind("@nogc")) fileNogc = true;
        }
        if (trimmed.canFind("{") && (trimmed.canFind("nothrow") || trimmed.canFind("@nogc"))
            && !trimmed.canFind("function")) {
            if (trimmed.canFind("nothrow") && blockNothrowDepth < 0) blockNothrowDepth = prevDepth;
            if (trimmed.canFind("@nogc") && blockNogcDepth < 0) blockNogcDepth = prevDepth;
        }

        if (matchFirst(code, constPtrRe)) {
            if (!hasInlineAllow(lines, i, "binding-const-ptr")) {
                findings ~= Finding(
                    rel, i + 1, "binding-const-ptr", Severity.error,
                    "use D syntax `const(T)*` instead of C-style `const*`",
                );
            }
        }

        if (code.canFind("function(") || code.canFind("function (")) {
            // Accumulate statement until `;` to handle multi-line function pointer aliases
            string stmt = code;
            size_t j = i + 1;
            bool bc = inBlockComment;
            int nd = nestingDepth;
            while (!stmt.canFind(";") && j < lines.length && j < i + 12) {
                stmt ~= " " ~ stripCommentsAndStrings(lines[j], bc, nd);
                j++;
            }

            immutable inScopeNothrow = fileNothrow || (blockNothrowDepth >= 0 && prevDepth > blockNothrowDepth);
            immutable inScopeNogc = fileNogc || (blockNogcDepth >= 0 && prevDepth > blockNogcDepth);
            immutable hasNothrow = inScopeNothrow || stmt.canFind("nothrow");
            immutable hasNogc = inScopeNogc || stmt.canFind("@nogc");

            if ((!hasNothrow || !hasNogc) && !hasInlineAllow(lines, i, "binding-const-ptr")) {
                findings ~= Finding(
                    rel, i + 1, "binding-const-ptr", Severity.warning,
                    "extern(C) function pointer should be `nothrow @nogc`",
                );
            }
        }

        foreach (c; code) {
            if (c == '{') braceDepth++;
            else if (c == '}') braceDepth--;
        }
        if (blockNothrowDepth >= 0 && braceDepth <= blockNothrowDepth) blockNothrowDepth = -1;
        if (blockNogcDepth >= 0 && braceDepth <= blockNogcDepth) blockNogcDepth = -1;
    }
}

// ---------------------------------------------------------------------------
// Rule 6: no-format-in-hotpath (`source/engine/**/*.d`)
// ---------------------------------------------------------------------------

bool isHotpathFormatAllowlisted(string rel) pure @safe {
    return rel.canFind("/assets/")
        || rel.canFind("/hotreload/")
        || rel.canFind("/project/")
        || rel.canFind("/meshopt/")
        || rel.canFind("/animation/offline/")
        || rel.canFind("animation/gltf_skin.d")
        || rel.canFind("animation/testing.d")
        || rel.canFind("reflect/schema.d")
        || rel.canFind("scene/kdl.d")
        || rel.canFind("scene/scene_kdl.d")
        || rel.canFind("scene/scene_file.d")
        || rel.canFind("scene/file/")
        || rel.canFind("scene/scene_load.d")
        || rel.canFind("scene/chunk_binary.d")
        || rel.canFind("scene/chunk_components.d")
        || rel.canFind("_tests.d");
}

void checkNoFormatInHotpath(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    if (hasFileAllow(lines, "no-format-in-hotpath"))
        return;

    auto utMask = computeUnittestMask(lines);
    bool inBlockComment = false;
    int nestingDepth = 0;
    bool importExplicitlyAllowed = false;

    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        if (utMask[i]) continue;
        immutable trimmed = code.strip();
        if (trimmed.length == 0) continue;

        if (matchFirst(code, stdFormatImportRe)) {
            // Selective `import std.format : sformat;` is stack-buffer @nogc.
            if (trimmed.canFind(": sformat;") || trimmed.canFind(": sformat "))
                continue;
            if (hasInlineAllow(lines, i, "no-format-in-hotpath")) {
                importExplicitlyAllowed = true;
                continue;
            }
            findings ~= Finding(
                rel, i + 1, "no-format-in-hotpath", Severity.error,
                "avoid `std.format` in engine runtime — use `FrameArena.fmt()` or `sformat`",
            );
            continue;
        }

        // Skip function/method declarations like `WGPUTextureFormat format() const ...`
        if (trimmed.canFind("format()") || trimmed.canFind("format(") && trimmed.canFind("const") && trimmed.canFind("{"))
            continue;

        if (!importExplicitlyAllowed && matchFirst(code, formatCallRe)) {
            if (!hasInlineAllow(lines, i, "no-format-in-hotpath")) {
                findings ~= Finding(
                    rel, i + 1, "no-format-in-hotpath", Severity.error,
                    "avoid allocating `format()` in engine runtime — use `FrameArena.fmt()`",
                );
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Rule 7: max-file-lines (`source/engine/**/*.d`)
// ---------------------------------------------------------------------------

enum size_t DEFAULT_MAX_FILE_LINES = 650;

/// Grandfathered files > 650 lines, capped at their current line count so god-files
/// cannot grow before Phase AI-7 splits them.
size_t maxLinesLimitFor(string rel) pure @safe {
    switch (rel) {
        case "source/engine/scene/scene3d_textured.d": return 3891;
        case "source/engine/assets/gltf.d": return 2070;
        case "source/engine/meshopt/cluster.d": return 1802;
        case "source/engine/scene/scene_kdl.d": return 1715;
        case "source/engine/scene/streamer.d": return 1568;
        case "source/engine/ui/render/batch.d": return 1400;
        case "source/engine/gpu/post.d": return 1296;
        case "source/engine/runtime/scene_load.d": return 1269;
        case "source/engine/graphics/decals.d": return 1269;
        case "source/engine/physics/body.d": return 1168;
        case "source/engine/meshopt/indexgen.d": return 1159;
        case "source/engine/graphics/sprite.d": return 1135;
        case "source/engine/gpu/pipeline.d": return 1083;
        case "source/engine/devtools/world_oracle.d": return 1080;
        case "source/engine/gpu/renderer.d": return 1050;
        case "source/engine/audio/engine.d": return 1002;
        case "source/engine/graphics/texture.d": return 996;
        case "source/engine/scene/chunk_components.d": return 967;
        case "source/engine/animation/offline/gltf_import.d": return 922;
        case "source/engine/scene/chunk_binary_nogc.d": return 895;
        case "source/engine/devtools/profiler.d": return 892;
        case "source/engine/ui/text/font.d": return 884;
        case "source/engine/gpu/shadow.d": return 873;
        case "source/engine/assets/asset_file.d": return 852;
        case "source/engine/scene/chunk_binary.d": return 795;
        case "source/engine/scene/kdl.d": return 768;
        case "source/engine/assets/bc.d": return 768;
        case "source/engine/meshopt/tangent.d": return 766;
        case "source/engine/runtime/builder.d": return 737;
        case "source/engine/meshopt/codec/vertex.d": return 735;
        case "source/engine/scene/prefab.d": return 733;
        case "source/engine/math/spline.d": return 727;
        case "source/engine/graphics/model.d": return 711;
        case "source/engine/scene/static_instances.d": return 707;
        case "source/engine/runtime/scene_renderer.d": return 682;
        case "source/engine/editor/commands.d": return 678;
        case "source/engine/ecs/scene_world.d": return 669;
        case "source/engine/animation/ragdoll.d": return 657;
        default: return DEFAULT_MAX_FILE_LINES;
    }
}

void checkMaxFileLines(string rel, const(string)[] lines, ref Finding[] findings) @safe {
    if (hasFileAllow(lines, "max-file-lines"))
        return;
    immutable limit = maxLinesLimitFor(rel);
    if (lines.length > limit) {
        findings ~= Finding(
            rel, lines.length, "max-file-lines", Severity.error,
            format("file has %s lines (limit %s) — split module instead of growing god-file", lines.length, limit),
        );
    }
}

// ---------------------------------------------------------------------------
// Rule 8: docs-catalog-sync (`docs/*.md` vs `docs/README.md`)
// ---------------------------------------------------------------------------

private string[] loadIgnoredDocPaths() @trusted {
    string[] ignored;
    foreach (ignoreFile; [".gitignore", ".git/info/exclude"]) {
        if (!exists(ignoreFile)) continue;
        foreach (raw; readText(ignoreFile).splitLines()) {
            immutable t = raw.strip();
            if (t.length == 0 || t.startsWith("#")) continue;
            auto norm = t.startsWith("/") ? t[1 .. $] : t;
            if (norm.startsWith("docs/"))
                ignored ~= norm;
        }
    }
    return ignored;
}

private bool isDocIgnored(string relPath, const(string)[] ignored) pure @safe {
    foreach (ig; ignored) {
        if (ig == relPath) return true;
    }
    return false;
}

string normalizePlanStatus(string raw) pure @safe {
    immutable low = raw.toLower();
    if (low.canFind("cancelled") || low.canFind("canceled")) return "cancelled";
    if (low.canFind("in progress") || low.canFind("in-progress")) return "in-progress";
    if (low.canFind("pending")) return "pending";
    if (low.canFind("done") || low.canFind("complete") || low.canFind("implemented") || low.canFind("delivered"))
        return "done";
    return "unknown";
}

private string extractLatestAiPhase(string text) @trusted {
    import std.regex : matchAll;
    string last;
    foreach (m; matchAll(text, aiPhaseTokenRe)) {
        last = m[1];
    }
    return last;
}

void checkDocsCatalogSync(string docsDir, ref Finding[] findings) @trusted {
    immutable readmePath = buildNormalizedPath(docsDir, "README.md");
    if (!exists(readmePath)) {
        findings ~= Finding("docs/README.md", 1, "docs-catalog-sync", Severity.error, "missing docs/README.md catalog");
        return;
    }

    immutable readmeText = readText(readmePath);
    auto readmeLines = readmeText.splitLines();
    auto ignored = loadIgnoredDocPaths();

    foreach (entry; dirEntries(docsDir, "*.md", SpanMode.shallow)) {
        immutable rel = normalizeRelPath(relativePath(entry.name));
        import std.path : baseName;
        immutable name = baseName(rel);
        if (name == "README.md") continue;
        if (isDocIgnored(rel, ignored)) continue;

        if (!readmeText.canFind(name)) {
            findings ~= Finding(
                "docs/README.md", 1, "docs-catalog-sync", Severity.error,
                format("doc `%s` is missing from docs/README.md catalog", rel),
            );
            continue;
        }

        if (name.startsWith("plan-")) {
            auto docLines = readText(entry.name).splitLines();
            validatePlanStatusSync(rel, name, docLines, readmeLines, findings);
        }
    }
}

void validatePlanStatusSync(string rel, string baseNameStr,
                            const(string)[] docLines, const(string)[] readmeLines,
                            ref Finding[] findings) @trusted {
    string docStatusRaw;
    size_t docStatusLine = 1;
    immutable scanLimit = docLines.length < 25 ? docLines.length : 25;
    foreach (i; 0 .. scanLimit) {
        if (auto m = matchFirst(docLines[i].strip(), statusHeaderRe)) {
            docStatusRaw = m[1].strip();
            docStatusLine = i + 1;
            break;
        }
    }

    if (docStatusRaw.length == 0) {
        findings ~= Finding(
            rel, 1, "docs-catalog-sync", Severity.error,
            "plan file is missing a `> **Status:** ...` header line",
        );
        return;
    }

    // Find matching catalog row in docs/README.md: `| [plan-foo.md](plan-foo.md) | ~tok | Status | Scope |`
    string readmeStatusCell;
    size_t readmeRowLine = 0;
    immutable linkNeedle = "[" ~ baseNameStr ~ "]";
    foreach (i, line; readmeLines) {
        immutable t = line.strip();
        if (!t.startsWith("|") || !t.canFind(linkNeedle)) continue;
        import std.string : split;
        auto cols = t.split("|");
        if (cols.length >= 5) {
            readmeStatusCell = cols[3].strip();
            readmeRowLine = i + 1;
            break;
        }
    }

    if (readmeStatusCell.length == 0) {
        findings ~= Finding(
            "docs/README.md", 1, "docs-catalog-sync", Severity.error,
            format("plan `%s` has no status table row in docs/README.md", baseNameStr),
        );
        return;
    }

    immutable docCat = normalizePlanStatus(docStatusRaw);
    immutable rowCat = normalizePlanStatus(readmeStatusCell);
    if (docCat != rowCat) {
        findings ~= Finding(
            rel, docStatusLine, "docs-catalog-sync", Severity.error,
            format("plan status `%s` (%s) does not match docs/README.md:%s `%s` (%s)",
                docCat, docStatusRaw, readmeRowLine, rowCat, readmeStatusCell),
        );
        return;
    }

    if (docCat == "in-progress") {
        immutable docAi = extractLatestAiPhase(docStatusRaw);
        if (docAi.length > 0 && !readmeStatusCell.canFind(docAi)) {
            findings ~= Finding(
                "docs/README.md", readmeRowLine, "docs-catalog-sync", Severity.error,
                format("docs/README.md row `%s` is out of sync with %s (%s)",
                    readmeStatusCell, rel, docAi),
            );
        }
    }
}

// ---------------------------------------------------------------------------
// Rule 9: meshopt-no-std-math (`source/engine/meshopt/**/*.d`)
// ---------------------------------------------------------------------------

void checkMeshoptNoStdMath(string rel, const(string)[] lines, ref Finding[] findings) @trusted {
    bool inBlockComment = false;
    int nestingDepth = 0;
    foreach (i, rawLine; lines) {
        immutable code = stripCommentsAndStrings(rawLine, inBlockComment, nestingDepth);
        if (code.length == 0) continue;
        if (matchFirst(code, stdMathImportRe) || matchFirst(code, stdAlgoSortImportRe)) {
            if (!hasInlineAllow(lines, i, "meshopt-no-std-math")) {
                findings ~= Finding(
                    rel, i + 1, "meshopt-no-std-math", Severity.error,
                    "forbid `std.math` and `std.algorithm.sort` in `engine.meshopt` (use `core.stdc.math` and `engine.meshopt.internal.sort`)",
                );
            }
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

@("lint: missing-safe, no-editor-in-runtime, binding-const-ptr, meshopt-no-std-math")
@safe unittest {
    // missing-safe: catches missing @safe:, allows pure barrel & combo attribute & lint:allow
    Finding[] fSafe;
    checkMissingSafe("source/engine/bad.d", [
        "module engine.bad;",
        "import std.stdio;",
        "struct S { int x; }",
    ], fSafe);
    assert(fSafe.length == 1 && fSafe[0].rule == "missing-safe" && fSafe[0].line == 3);

    Finding[] fSafeOk;
    checkMissingSafe("source/engine/good.d", [
        "module engine.good;",
        "pure nothrow @nogc @safe:",
        "struct S { int x; }",
    ], fSafeOk);
    assert(fSafeOk.length == 0);

    Finding[] fBarrel;
    checkMissingSafe("source/engine/package.d", [
        "module engine;",
        "public import engine.core;",
    ], fBarrel);
    assert(fBarrel.length == 0);

    Finding[] fSafeAllow;
    checkMissingSafe("source/engine/exempt.d", [
        "// lint:allow(missing-safe): low-level SIMD",
        "module engine.exempt;",
        "void f() {}",
    ], fSafeAllow);
    assert(fSafeAllow.length == 0);

    // no-editor-in-runtime
    Finding[] fEd;
    checkNoEditorInRuntime("source/engine/runtime/foo.d", [
        "// import engine.editor;",
        "import engine.editor.picking;",
        "import engine.editor; // lint:allow(no-editor-in-runtime): test",
    ], fEd);
    assert(fEd.length == 1 && fEd[0].line == 2 && fEd[0].rule == "no-editor-in-runtime");

    // binding-const-ptr
    Finding[] fBind;
    checkBindingConstPtr("source/bindings/foo.d", [
        "void foo(int const* p);",
        "alias CbBad = extern(C) void function(int);",
        "alias CbOk = extern(C) void function(int) nothrow @nogc;",
    ], fBind);
    assert(fBind.length == 2);
    assert(fBind[0].line == 1 && fBind[0].severity == Severity.error);
    assert(fBind[1].line == 2 && fBind[1].severity == Severity.warning);

    // meshopt-no-std-math
    Finding[] fMesh;
    checkMeshoptNoStdMath("source/engine/meshopt/foo.d", [
        "import std.math : sqrt;",
        "import std.algorithm : sort;",
        "import core.stdc.math : sqrtf;",
    ], fMesh);
    assert(fMesh.length == 2 && fMesh[0].line == 1 && fMesh[1].line == 2);
}

@("lint: no-format-in-hotpath, max-file-lines, docs-catalog-sync")
@safe unittest {
    // no-format-in-hotpath
    Finding[] fHot;
    checkNoFormatInHotpath("source/engine/gpu/bad.d", [
        "import std.format : format;",
        "void frame() { auto s = format(\"%s\", 1); }",
        "WGPUTextureFormat format() const { return fmt; }",
        "unittest { auto s = format(\"%s\", 1); }",
    ], fHot);
    assert(fHot.length == 2 && fHot[0].line == 1 && fHot[1].line == 2);

    Finding[] fHotAllow;
    checkNoFormatInHotpath("source/engine/devtools/ok.d", [
        "import std.format : sformat;",
        "import std.format : format; // lint:allow(no-format-in-hotpath): CLI only",
        "void cli() { auto s = format(\"%s\", 1); }",
    ], fHotAllow);
    assert(fHotAllow.length == 0);

    // max-file-lines
    auto manyLines = new string[651];
    foreach (ref l; manyLines) l = "// line";
    Finding[] fMax;
    checkMaxFileLines("source/engine/new_file.d", manyLines, fMax);
    assert(fMax.length == 1 && fMax[0].rule == "max-file-lines");

    Finding[] fLegacy;
    checkMaxFileLines("source/engine/animation/ragdoll.d", manyLines, fLegacy);
    assert(fLegacy.length == 0); // 651 <= 657 grandfathered cap

    // docs-catalog-sync: validatePlanStatusSync
    Finding[] fDocs;
    validatePlanStatusSync(
        "docs/plan-ai-native.md",
        "plan-ai-native.md",
        [
            "# Plan",
            "> **Status:** in progress (AI-0, AI-6 done)",
        ],
        [
            "| [plan-ai-native.md](plan-ai-native.md) | 13k | In progress (`AI-0`..`AI-5` done) | Scope |",
        ],
        fDocs,
    );
    assert(fDocs.length == 1 && fDocs[0].rule == "docs-catalog-sync");

    Finding[] fDocsOk;
    validatePlanStatusSync(
        "docs/plan-ai-native.md",
        "plan-ai-native.md",
        [
            "# Plan",
            "> **Status:** in progress (AI-0, AI-6 done)",
        ],
        [
            "| [plan-ai-native.md](plan-ai-native.md) | 13k | In progress (`AI-0`..`AI-6` done) | Scope |",
        ],
        fDocsOk,
    );
    assert(fDocsOk.length == 0);
}
