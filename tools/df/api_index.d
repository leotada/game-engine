/// Compiler-driven public API index powered by `dmd -X` (`.engine/api.json`).
module tools.df.api_index;

import std.algorithm : canFind, endsWith, sort, startsWith;
import std.array : appender, join;
import std.conv : to;
import std.file : dirEntries, exists, mkdirRecurse, readText, rename, SpanMode, timeLastModified;
import std.format : format;
import std.json;
import std.path : buildNormalizedPath, dirName;
import std.stdio : stderr, writeln, writefln;
import std.string : indexOf, lastIndexOf, replace, split, strip, toLower;
import tools.df.util;

@safe:

enum string API_CACHE_REL = ".engine/api.json";

struct ApiOptions {
    string query;
    string searchQuery;
    bool rebuild = false;
    bool full = false;
    bool jsonOutput = false;
}

private struct SymbolHit {
    string moduleName;
    string file;
    string qualName;
    string kind;
    long line;
    const(JSONValue)* node;
}

/// Entry point for `df api ...`. Returns process exit code.
int runApiCommand(const(string)[] args) @trusted {
    ApiOptions opts;
    for (size_t i = 0; i < args.length; i++) {
        immutable a = args[i];
        if (a == "--rebuild") {
            opts.rebuild = true;
        } else if (a == "--full") {
            opts.full = true;
        } else if (a == "--json") {
            opts.jsonOutput = true;
        } else if (a == "--search" || a == "-s") {
            if (i + 1 >= args.length) {
                stderr.writeln("df api: --search requires a query");
                return 2;
            }
            opts.searchQuery = args[++i];
        } else if (a.startsWith("--search=")) {
            opts.searchQuery = a["--search=".length .. $];
        } else if (a.startsWith("-")) {
            stderr.writefln("df api: unknown flag `%s`", a);
            return 2;
        } else if (opts.query.length == 0) {
            opts.query = a;
        } else {
            stderr.writefln("df api: unexpected argument `%s`", a);
            return 2;
        }
    }

    immutable repoRoot = findRepoRoot();
    immutable cachePath = buildNormalizedPath(repoRoot, API_CACHE_REL);
    string buildErr;
    if (!ensureApiCache(repoRoot, cachePath, opts.rebuild, buildErr)) {
        stderr.writeln(buildErr);
        return 1;
    }

    JSONValue root;
    try {
        root = parseJSON(readText(cachePath));
    } catch (Exception e) {
        stderr.writefln("df api: failed to parse %s: %s", API_CACHE_REL, e.msg);
        return 1;
    }

    if (root.type != JSONType.array) {
        stderr.writefln("df api: unexpected JSON root in %s", API_CACHE_REL);
        return 1;
    }

    return executeQuery(root.array, opts, repoRoot);
}

/// Rebuilds `.engine/api.json` via `dmd -X` if missing, stale, or `forceRebuild` is true.
bool ensureApiCache(string repoRoot, string cachePath, bool forceRebuild, out string errMsg) @trusted {
    auto sources = collectEngineSources(repoRoot);
    if (sources.length == 0) {
        errMsg = "df api: no .d files found under source/engine/";
        return false;
    }

    if (!forceRebuild && exists(cachePath)) {
        immutable cacheMtime = timeLastModified(cachePath);
        bool stale = false;
        foreach (src; sources) {
            if (timeLastModified(src) > cacheMtime) {
                stale = true;
                break;
            }
        }
        if (!stale) return true;
    }

    immutable cacheDir = dirName(cachePath);
    if (!exists(cacheDir)) {
        mkdirRecurse(cacheDir);
    }

    immutable tmpPath = cachePath ~ ".tmp";
    string[] cmd = [
        "dmd",
        "-X", "-D", "-o-",
        "-Xf=" ~ tmpPath,
        "-Df=/dev/null",
        "-preview=dip1000",
        "-Isource",
        "-Ivendor/zipd",
        "-Isource/bindings/box3d",
        "-Isource/bindings/recast",
        "-Jassets/shaders",
        "-P-std=c17",
        "-P-Ivendor/box3d/include",
    ];
    foreach (src; sources) {
        cmd ~= toRepoRelPath(src, repoRoot);
    }

    auto res = runProcess(cmd, null, repoRoot);
    if (res.exitCode != 0) {
        auto diags = normalizeDiagnostics(res.stdoutText ~ "\n" ~ res.stderrText, repoRoot);
        if (diags.length > 0) {
            errMsg = diags.join("\n");
        } else {
            errMsg = format("df api: dmd -X failed (exit %d)", res.exitCode);
        }
        return false;
    }

    rename(tmpPath, cachePath);
    return true;
}

/// Collects all `*.d` files under `source/engine/`, sorted deterministically.
string[] collectEngineSources(string repoRoot) @trusted {
    immutable engineDir = buildNormalizedPath(repoRoot, "source", "engine");
    string[] files;
    if (!exists(engineDir)) return files;
    foreach (entry; dirEntries(engineDir, "*.d", SpanMode.depth)) {
        files ~= entry.name;
    }
    files.sort();
    return files;
}

/// Executes the parsed query against the array of `dmd -X` module JSON objects.
int executeQuery(const(JSONValue)[] modules, ApiOptions opts, string repoRoot = null) @trusted {
    if (opts.searchQuery.length > 0) {
        return querySearch(modules, opts, repoRoot);
    }
    if (opts.query.length == 0) {
        return queryPackages(modules, opts);
    }

    immutable q = opts.query;
    // 1. Exact module match (e.g. `engine.graphics.material`), unless it's a `package.d` with submodules.
    foreach (ref m; modules) {
        if (jsonStr(m, "name") == q) {
            immutable mfile = jsonStr(m, "file");
            if (!(mfile.endsWith("/package.d") || mfile.endsWith("\\package.d"))) {
                return queryModule(m, opts, repoRoot);
            }
        }
    }

    // 2. Package match (e.g. `engine.physics` or `physics`)
    immutable pkgPrefix = q.startsWith("engine.") ? q : ("engine." ~ q);
    const(JSONValue)*[] pkgModules;
    foreach (ref m; modules) {
        immutable mname = jsonStr(m, "name");
        if (mname == pkgPrefix || mname.startsWith(pkgPrefix ~ ".")) {
            pkgModules ~= &m;
        }
    }
    if (pkgModules.length > 0 && !q.canFind(".package")) {
        // Also check if `q` itself is a symbol inside a module before assuming package if only 1 hit?
        // Package names like `engine.physics` or `physics` don't collide with PascalCase symbols.
        if (q.toLower() == q) {
            return queryPackage(pkgPrefix, pkgModules, opts, repoRoot);
        }
    }

    // 3. Symbol lookup (`Symbol` or `module.Symbol`)
    SymbolHit[] hits;
    findSymbols(modules, q, hits, repoRoot);
    if (hits.length > 0) {
        return querySymbolHits(hits, opts);
    }

    // Fallback: if package modules existed (e.g. mixed case), show package.
    if (pkgModules.length > 0) {
        return queryPackage(pkgPrefix, pkgModules, opts, repoRoot);
    }

    if (opts.jsonOutput) {
        writeln(`{"ok":false,"error":"symbol or module not found"}`);
    } else {
        stderr.writefln("df api: no match for `%s` (try `df api --search %s`)", q, q);
    }
    return 1;
}

private int queryPackages(const(JSONValue)[] modules, ApiOptions opts) @trusted {
    struct PkgInfo {
        string name;
        size_t moduleCount;
        string summary;
    }

    PkgInfo[string] pkgMap;
    foreach (ref m; modules) {
        immutable mname = jsonStr(m, "name");
        if (!mname.startsWith("engine.")) continue;
        immutable rest = mname["engine.".length .. $];
        immutable dot = rest.indexOf('.');
        immutable pkgName = dot >= 0 ? ("engine." ~ rest[0 .. dot]) : mname;

        if (auto p = pkgName in pkgMap) {
            p.moduleCount++;
            if (mname == pkgName ~ ".package" || mname == pkgName) {
                immutable c = firstSentence(jsonStr(m, "comment"));
                if (c.length > 0) p.summary = c;
            }
        } else {
            PkgInfo info;
            info.name = pkgName;
            info.moduleCount = 1;
            if (mname == pkgName ~ ".package" || mname == pkgName) {
                info.summary = firstSentence(jsonStr(m, "comment"));
            }
            pkgMap[pkgName] = info;
        }
    }

    string[] keys = pkgMap.keys;
    keys.sort();

    if (opts.jsonOutput) {
        auto buf = appender!string();
        buf.put(`{"packages":[`);
        foreach (i, k; keys) {
            if (i > 0) buf.put(",");
            immutable p = pkgMap[k];
            buf.put(format(`{"name":"%s","modules":%s,"summary":"%s"}`,
                jsonEscape(p.name), p.moduleCount, jsonEscape(p.summary)));
        }
        buf.put(`]}`);
        writeln(buf.data);
        return 0;
    }

    writefln("engine.* packages (%s):", keys.length);
    foreach (k; keys) {
        immutable p = pkgMap[k];
        if (p.summary.length > 0) {
            writefln("  %s (%s) — %s", p.name, p.moduleCount, p.summary);
        } else {
            writefln("  %s (%s)", p.name, p.moduleCount);
        }
    }
    return 0;
}

private int queryPackage(string pkgName, const(JSONValue)*[] pkgModules, ApiOptions opts, string repoRoot) @trusted {
    pkgModules.sort!((a, b) => jsonStr(*a, "name") < jsonStr(*b, "name"));

    if (opts.jsonOutput) {
        auto buf = appender!string();
        buf.put(format(`{"package":"%s","modules":[`, jsonEscape(pkgName)));
        foreach (i, mp; pkgModules) {
            if (i > 0) buf.put(",");
            immutable mname = jsonStr(*mp, "name");
            immutable file = toRepoRelPath(jsonStr(*mp, "file"), repoRoot);
            auto syms = topPublicNames(*mp);
            buf.put(format(`{"name":"%s","file":"%s","symbols":[`, jsonEscape(mname), jsonEscape(file)));
            foreach (j, s; syms) {
                if (j > 0) buf.put(",");
                buf.put(format(`"%s"`, jsonEscape(s)));
            }
            buf.put(`]}`);
        }
        buf.put(`]}`);
        writeln(buf.data);
        return 0;
    }

    writefln("%s (%s modules):", pkgName, pkgModules.length);
    foreach (mp; pkgModules) {
        immutable mname = jsonStr(*mp, "name");
        auto syms = topPublicNames(*mp);
        immutable maxSyms = opts.full ? syms.length : (syms.length > 8 ? 8 : syms.length);
        string symList = syms[0 .. maxSyms].join(", ");
        if (syms.length > maxSyms) {
            symList ~= format(", +%s more", syms.length - maxSyms);
        }
        if (symList.length > 0) {
            writefln("  %s: %s", mname, symList);
        } else {
            writefln("  %s", mname);
        }
    }
    return 0;
}

private int queryModule(ref const JSONValue mod, ApiOptions opts, string repoRoot) @trusted {
    immutable mname = jsonStr(mod, "name");
    immutable file = toRepoRelPath(jsonStr(mod, "file"), repoRoot);
    immutable doc = firstSentence(jsonStr(mod, "comment"));

    const(JSONValue)*[] pubMembers;
    if (auto mems = "members" in mod) {
        if (mems.type == JSONType.array) {
            foreach (ref mem; mems.array) {
                if (isPublicDecl(mem)) pubMembers ~= &mem;
            }
        }
    }

    if (opts.jsonOutput) {
        auto buf = appender!string();
        buf.put(format(`{"module":"%s","file":"%s","doc":"%s","members":[`,
            jsonEscape(mname), jsonEscape(file), jsonEscape(doc)));
        foreach (i, mp; pubMembers) {
            if (i > 0) buf.put(",");
            buf.put(format(`{"name":"%s","kind":"%s","line":%s}`,
                jsonEscape(jsonStr(*mp, "name")),
                jsonEscape(jsonStr(*mp, "kind")),
                jsonInt(*mp, "line")));
        }
        buf.put(`]}`);
        writeln(buf.data);
        return 0;
    }

    writefln("module %s — %s", mname, file);
    if (doc.length > 0) writefln("  %s", doc);

    immutable limit = opts.full ? pubMembers.length : (pubMembers.length > 30 ? 30 : pubMembers.length);
    foreach (mp; pubMembers[0 .. limit]) {
        immutable kind = jsonStr(*mp, "kind");
        immutable name = jsonStr(*mp, "name");
        immutable line = jsonInt(*mp, "line");
        if (kind == "function") {
            writefln("  %s (%s:%s)", formatFunctionSig(*mp), file, line);
        } else {
            immutable mdoc = firstSentence(jsonStr(*mp, "comment"));
            if (mdoc.length > 0) {
                writefln("  %s %s (L%s) — %s", kind, name, line, mdoc);
            } else {
                writefln("  %s %s (L%s)", kind, name, line);
            }
        }
    }
    if (pubMembers.length > limit) {
        writefln("  ... +%s more (use --full)", pubMembers.length - limit);
    }
    return 0;
}

private int querySymbolHits(SymbolHit[] hits, ApiOptions opts) @trusted {
    if (opts.jsonOutput) {
        auto buf = appender!string();
        buf.put(`{"matches":[`);
        foreach (i, ref h; hits) {
            if (i > 0) buf.put(",");
            buf.put(format(`{"symbol":"%s","kind":"%s","file":"%s","line":%s,"doc":"%s"}`,
                jsonEscape(h.qualName),
                jsonEscape(h.kind),
                jsonEscape(h.file),
                h.line,
                jsonEscape(firstSentence(jsonStr(*h.node, "comment")))));
        }
        buf.put(`]}`);
        writeln(buf.data);
        return 0;
    }

    immutable showCount = opts.full ? hits.length : (hits.length > 3 ? 3 : hits.length);
    foreach (i; 0 .. showCount) {
        if (i > 0) writeln();
        printSymbolDetail(hits[i], opts.full);
    }
    if (hits.length > showCount) {
        writefln("\n... +%s other matches (use `df api <module.Symbol>` or `--full`)", hits.length - showCount);
    }
    return 0;
}

private void printSymbolDetail(ref const SymbolHit hit, bool full) @trusted {
    immutable node = *hit.node;
    immutable doc = firstSentence(jsonStr(node, "comment"));
    writefln("%s %s — %s:%s", hit.kind, hit.qualName, hit.file, hit.line);
    if (doc.length > 0) writefln("  %s", doc);

    if (hit.kind == "function" || hit.kind == "constructor") {
        writefln("  %s", formatFunctionSig(node));
        return;
    }
    if (hit.kind == "alias" || hit.kind == "variable") {
        immutable typ = formatTypeFromNode(node);
        immutable initVal = cleanLiteral(jsonStr(node, "init"));
        if (initVal.length > 0) {
            writefln("  %s %s = %s", typ, jsonStr(node, "name"), initVal);
        } else if (typ.length > 0) {
            writefln("  %s %s", typ, jsonStr(node, "name"));
        }
        return;
    }

    if (auto mems = "members" in node) {
        if (mems.type != JSONType.array) return;
        string[] fields;
        string[] methods;
        string[] enumVals;
        foreach (ref sub; mems.array) {
            if (!isPublicDecl(sub)) continue;
            immutable skind = jsonStr(sub, "kind");
            immutable sname = jsonStr(sub, "name");
            if (skind == "enum member") {
                immutable val = jsonStr(sub, "value");
                enumVals ~= val.length > 0 ? format("%s = %s", sname, val) : sname;
            } else if (skind == "variable") {
                immutable typ = formatTypeFromNode(sub);
                immutable initVal = cleanLiteral(jsonStr(sub, "init"));
                if (initVal.length > 0) {
                    fields ~= format("%s %s = %s", typ, sname, initVal);
                } else {
                    fields ~= format("%s %s", typ, sname);
                }
            } else if (skind == "function" || skind == "constructor" || skind == "template") {
                methods ~= formatFunctionSig(sub);
            }
        }

        if (enumVals.length > 0) {
            immutable maxE = full ? enumVals.length : (enumVals.length > 24 ? 24 : enumVals.length);
            writefln("  members (%s):", enumVals.length);
            foreach (e; enumVals[0 .. maxE]) writefln("    %s", e);
            if (enumVals.length > maxE) writefln("    ... +%s more (use --full)", enumVals.length - maxE);
        }
        if (fields.length > 0) {
            immutable maxF = full ? fields.length : (fields.length > 20 ? 20 : fields.length);
            writefln("  fields (%s):", fields.length);
            foreach (f; fields[0 .. maxF]) writefln("    %s", f);
            if (fields.length > maxF) writefln("    ... +%s more (use --full)", fields.length - maxF);
        }
        if (methods.length > 0) {
            immutable maxM = full ? methods.length : (methods.length > 20 ? 20 : methods.length);
            writefln("  methods (%s):", methods.length);
            foreach (m; methods[0 .. maxM]) writefln("    %s", m);
            if (methods.length > maxM) writefln("    ... +%s more (use --full)", methods.length - maxM);
        }
    }
}

private int querySearch(const(JSONValue)[] modules, ApiOptions opts, string repoRoot) @trusted {
    immutable needle = opts.searchQuery.toLower();
    SymbolHit[] hits;

    void walk(ref const JSONValue node, string modName, string file, string prefix) {
        if (auto mems = "members" in node) {
            if (mems.type != JSONType.array) return;
            foreach (ref sub; mems.array) {
                if (!isPublicDecl(sub)) continue;
                immutable name = jsonStr(sub, "name");
                if (name.length == 0 || name.startsWith("__")) continue;
                immutable qual = prefix.length > 0 ? (prefix ~ "." ~ name) : name;
                immutable kind = jsonStr(sub, "kind");
                if (qual.toLower().canFind(needle)) {
                    hits ~= SymbolHit(modName, file, qual, kind, jsonInt(sub, "line"), &sub);
                }
                if (kind == "struct" || kind == "union" || kind == "enum" || kind == "interface" || kind == "template") {
                    walk(sub, modName, file, qual);
                }
            }
        }
    }

    foreach (ref m; modules) {
        immutable mname = jsonStr(m, "name");
        immutable file = toRepoRelPath(jsonStr(m, "file"), repoRoot);
        walk(m, mname, file, mname);
    }

    immutable cap = opts.full ? hits.length : (hits.length > 25 ? 25 : hits.length);
    if (opts.jsonOutput) {
        auto buf = appender!string();
        buf.put(`{"matches":[`);
        foreach (i, ref h; hits[0 .. cap]) {
            if (i > 0) buf.put(",");
            buf.put(format(`{"symbol":"%s","kind":"%s","file":"%s","line":%s}`,
                jsonEscape(h.qualName), jsonEscape(h.kind), jsonEscape(h.file), h.line));
        }
        buf.put(format(`],"total":%s}`, hits.length));
        writeln(buf.data);
        return 0;
    }

    if (hits.length == 0) {
        stderr.writefln("df api: no symbols matching `%s`", opts.searchQuery);
        return 1;
    }

    foreach (ref h; hits[0 .. cap]) {
        writefln("%s (%s) — %s:%s", h.qualName, h.kind, h.file, h.line);
    }
    if (hits.length > cap) {
        writefln("... showing %s of %s matches (use --full)", cap, hits.length);
    }
    return 0;
}

private void findSymbols(const(JSONValue)[] modules, string query, ref SymbolHit[] hits, string repoRoot) @trusted {
    void walk(ref const JSONValue node, string modName, string file, string prefix) {
        if (auto mems = "members" in node) {
            if (mems.type != JSONType.array) return;
            foreach (ref sub; mems.array) {
                if (!isPublicDecl(sub)) continue;
                immutable name = jsonStr(sub, "name");
                if (name.length == 0 || name.startsWith("__")) continue;
                immutable qual = prefix ~ "." ~ name;
                immutable shortQual = qual.startsWith(modName ~ ".") ? qual[modName.length + 1 .. $] : qual;
                if (name == query || qual == query || shortQual == query) {
                    hits ~= SymbolHit(modName, file, qual, jsonStr(sub, "kind"), jsonInt(sub, "line"), &sub);
                }
                immutable kind = jsonStr(sub, "kind");
                if (kind == "struct" || kind == "union" || kind == "enum" || kind == "interface") {
                    walk(sub, modName, file, qual);
                }
            }
        }
    }

    foreach (ref m; modules) {
        immutable mname = jsonStr(m, "name");
        immutable file = toRepoRelPath(jsonStr(m, "file"), repoRoot);
        walk(m, mname, file, mname);
    }
}

private string[] topPublicNames(ref const JSONValue mod) @trusted {
    string[] names;
    if (auto mems = "members" in mod) {
        if (mems.type != JSONType.array) return names;
        foreach (ref sub; mems.array) {
            if (!isPublicDecl(sub)) continue;
            immutable name = jsonStr(sub, "name");
            if (name.length == 0 || name.startsWith("__")) continue;
            names ~= name;
        }
    }
    return names;
}

private bool isPublicDecl(ref const JSONValue node) @trusted {
    immutable kind = jsonStr(node, "kind");
    if (kind == "import" || kind == "generated function" || kind == "destructor") return false;
    immutable prot = jsonStr(node, "protection");
    if (prot == "private" || prot == "package" || prot == "protected") return false;
    immutable name = jsonStr(node, "name");
    if (name.startsWith("__")) return false;
    return true;
}

/// Formats a type string from a `dmd -X` node using `originalType`, `type`, or `core.demangle`.
string formatTypeFromNode(ref const JSONValue node) @trusted {
    immutable orig = jsonStr(node, "originalType");
    if (orig.length > 0) return simplifyType(orig);
    immutable typ = jsonStr(node, "type");
    if (typ.length > 0) return simplifyType(typ);
    immutable deco = jsonStr(node, "deco");
    if (deco.length > 0) return demangleTypeStr(deco);
    return "";
}

/// Formats a function/constructor/template signature concisely.
string formatFunctionSig(ref const JSONValue node) @trusted {
    immutable name = jsonStr(node, "name");
    immutable kind = jsonStr(node, "kind");

    string[] paramParts;
    if (auto parms = "parameters" in node) {
        if (parms.type == JSONType.array) {
            foreach (ref p; parms.array) {
                immutable pname = jsonStr(p, "name");
                immutable ptype = formatTypeFromNode(p);
                if (ptype.length > 0 && pname.length > 0) {
                    paramParts ~= ptype ~ " " ~ pname;
                } else if (ptype.length > 0) {
                    paramParts ~= ptype;
                } else if (pname.length > 0) {
                    paramParts ~= pname;
                }
            }
        }
    }

    string retType;
    string fnAttrs;
    immutable deco = jsonStr(node, "deco");
    if (deco.length > 0) {
        string dem = demangleTypeStr(deco);
        string outerQual;
        foreach (qual; ["const", "immutable", "shared", "inout"]) {
            if (dem.startsWith(qual ~ "(") && dem.endsWith(")")) {
                outerQual = qual;
                dem = dem[qual.length + 1 .. $ - 1].strip();
                break;
            }
        }
        immutable fnIdx = dem.indexOf(" function(");
        if (fnIdx > 0) {
            retType = dem[0 .. fnIdx].strip();
            immutable closeIdx = dem.lastIndexOf(')');
            if (closeIdx > fnIdx && closeIdx + 1 < dem.length) {
                fnAttrs = dem[closeIdx + 1 .. $].strip();
            }
            if (outerQual.length > 0) {
                fnAttrs = fnAttrs.length > 0 ? (outerQual ~ " " ~ fnAttrs) : outerQual;
            }
        }
    }

    string[] storage;
    if (auto sc = "storageClass" in node) {
        if (sc.type == JSONType.array) {
            foreach (ref s; sc.array) {
                if (s.type == JSONType.string) {
                    immutable sv = s.str;
                    if (!fnAttrs.canFind(sv)) storage ~= sv;
                }
            }
        }
    }

    auto buf = appender!string();
    if (kind == "template") buf.put("template ");
    if (retType.length > 0 && kind != "constructor") {
        buf.put(retType);
        buf.put(' ');
    }
    buf.put(name);
    buf.put('(');
    buf.put(paramParts.join(", "));
    buf.put(')');
    if (storage.length > 0) {
        buf.put(' ');
        buf.put(storage.join(" "));
    }
    if (fnAttrs.length > 0) {
        buf.put(' ');
        buf.put(fnAttrs);
    }
    return buf.data;
}

private string demangleTypeStr(string deco) @trusted {
    import core.demangle : demangleType;
    try {
        immutable raw = demangleType(deco).idup;
        return simplifyType(raw);
    } catch (Exception) {
        return deco;
    }
}

/// Strips redundant `engine.<pkg>.<mod>.` qualifiers and normalizes `immutable(char)[]` -> `string`.
string simplifyType(string t) pure @safe {
    string s = t.replace("immutable(char)[]", "string");
    // Strip `engine.<pkg>.<mod>.` (and `engine.<pkg>.<subpkg>.<mod>.`) qualifiers.
    auto outBuf = appender!string();
    size_t i = 0;
    while (i < s.length) {
        if (s[i .. $].startsWith("engine.") && (i == 0 || !isIdentChar(s[i - 1]))) {
            size_t j = i + "engine.".length;
            size_t lastDot = j;
            while (j < s.length && (isIdentChar(s[j]) || s[j] == '.')) {
                if (s[j] == '.') lastDot = j;
                j++;
            }
            if (lastDot > i + "engine.".length && lastDot + 1 < j) {
                // Keep only the final symbol name after the module path.
                outBuf.put(s[lastDot + 1 .. j]);
                i = j;
                continue;
            }
        }
        outBuf.put(s[i++]);
    }
    return outBuf.data;
}

private bool isIdentChar(char c) pure nothrow @safe {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

private string cleanLiteral(string lit) pure @safe {
    if (lit.length == 0) return "";
    string s = lit.replace(".0F", ".0").replace("F,", ",").replace("F]", "]");
    if (s.endsWith("F") && s.length >= 2 && s[$ - 2] >= '0' && s[$ - 2] <= '9') {
        s = s[0 .. $ - 1];
    }
    return s;
}

/// Extracts the first sentence of a DDoc comment (capped at 120 chars).
string firstSentence(string comment) pure @safe {
    immutable s = comment.strip();
    if (s.length == 0) return "";
    // Collapse newlines/multiple spaces.
    auto buf = appender!string();
    bool prevSpace = false;
    foreach (char c; s) {
        if (c == '\n' || c == '\r' || c == '\t' || c == ' ') {
            if (!prevSpace) {
                buf.put(' ');
                prevSpace = true;
            }
        } else {
            buf.put(c);
            prevSpace = false;
        }
    }
    string flat = buf.data.strip();
    // Stop at first `. ` or end of string.
    immutable dotIdx = flat.indexOf(". ");
    if (dotIdx > 0) flat = flat[0 .. dotIdx + 1];
    if (flat.length > 120) flat = flat[0 .. 117] ~ "...";
    return flat;
}

private string jsonStr(ref const JSONValue obj, string key) @trusted {
    if (obj.type != JSONType.object) return "";
    if (auto p = key in obj) {
        if (p.type == JSONType.string) return p.str;
    }
    return "";
}

private long jsonInt(ref const JSONValue obj, string key) @trusted {
    if (obj.type != JSONType.object) return 0;
    if (auto p = key in obj) {
        if (p.type == JSONType.integer) return p.integer;
        if (p.type == JSONType.uinteger) return cast(long) p.uinteger;
    }
    return 0;
}

@("api_index: simplifyType and firstSentence")
@safe unittest {
    assert(simplifyType("engine.math.vec.Vec3") == "Vec3");
    assert(simplifyType("immutable(char)[]") == "string");
    assert(simplifyType("engine.math.quat.Quat function(engine.math.vec.Vec3, float) pure @nogc")
        == "Quat function(Vec3, float) pure @nogc");
    assert(firstSentence("  First sentence here.\nSecond sentence ignored. ") == "First sentence here.");
}

@("api_index: parses dmd -X JSON fixture, filters private, formats compact MaterialParams")
@trusted unittest {
    immutable fixture = `[
      {
        "name": "engine.graphics.material",
        "kind": "module",
        "file": "source/engine/graphics/material.d",
        "comment": "Material — PBR metallic-roughness bind group.\nMore details.",
        "members": [
          {
            "name": "internalHelper",
            "kind": "function",
            "protection": "private",
            "line": 10
          },
          {
            "name": "MaterialParams",
            "kind": "struct",
            "protection": "public",
            "line": 84,
            "comment": "Canonical OpenPBR uniform block.",
            "members": [
              {
                "name": "baseColor",
                "kind": "variable",
                "protection": "public",
                "line": 86,
                "deco": "G3f",
                "init": "[1.0F, 1.0F, 1.0F]"
              },
              {
                "name": "baseWeight",
                "kind": "variable",
                "protection": "public",
                "line": 87,
                "deco": "f",
                "init": "1.0F"
              }
            ]
          }
        ]
      }
    ]`;
    auto parsed = parseJSON(fixture);
    SymbolHit[] hits;
    findSymbols(parsed.array, "MaterialParams", hits, null);
    assert(hits.length == 1);
    assert(hits[0].qualName == "engine.graphics.material.MaterialParams");
    assert(hits[0].line == 84);
    assert(topPublicNames(parsed.array[0]) == ["MaterialParams"]);

    auto members = (*hits[0].node)["members"].array;
    assert(formatTypeFromNode(members[0]) == "float[3]");
    assert(formatTypeFromNode(members[1]) == "float");
}
