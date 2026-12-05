/// Reusable KDL AST builders, query helpers, and single-node formatting.
module engine.scene.kdl_utils;

import std.conv : to;
import std.exception : enforce;
import engine.scene.kdl;

@safe:

/// Format a single `KdlNode` as canonical KDL text.
string formatKdlNode(const KdlNode node) {
    KdlDocument doc;
    doc.nodes = [dupNode(node)];
    return formatKdl(doc);
}

KdlNode dupNode(const ref KdlNode n) pure nothrow {
    KdlNode outN;
    outN.name = n.name;
    outN.span = n.span;
    outN.leadingComments = n.leadingComments.dup;
    foreach (ref const a; n.args)
        outN.args ~= KdlArg(dupVal(a.value), a.span);
    foreach (ref const p; n.props)
        outN.props ~= KdlProp(p.key, dupVal(p.value), p.span, p.valueSpan);
    foreach (ref const c; n.children)
        outN.children ~= dupNode(c);
    return outN;
}

KdlValue dupVal(const ref KdlValue v) pure nothrow {
    KdlValue outV;
    outV.kind = v.kind;
    outV.strVal = v.strVal;
    outV.intVal = v.intVal;
    outV.floatVal = v.floatVal;
    outV.boolVal = v.boolVal;
    if (v.tupleVals.length > 0)
        outV.tupleVals = v.tupleVals.dup;
    return outV;
}

/// Parse a single-node KDL string (e.g. from `formatKdlNode`).
KdlNode parseKdlNode(string text) {
    auto doc = parseKdl(text);
    enforce(doc.nodes.length == 1, "expected a single KDL node");
    return doc.nodes[0];
}

// ---------------------------------------------------------------------------
// Builders
// ---------------------------------------------------------------------------

KdlNode makeKdlNode(string name) pure nothrow {
    KdlNode n;
    n.name = name;
    return n;
}

void addProp(ref KdlNode n, string key, string val) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromString(val));
}

void addProp(ref KdlNode n, string key, long val) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromInt(val));
}

void addProp(ref KdlNode n, string key, ulong val) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromInt(cast(long) val));
}

void addProp(ref KdlNode n, string key, double val) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromFloat(val));
}

void addProp(ref KdlNode n, string key, bool val) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromBool(val));
}

void addPropTuple(ref KdlNode n, string key, scope const(double)[] vals) pure nothrow {
    n.props ~= KdlProp(key, KdlValue.fromTuple(vals.dup));
}

void addPropTuple(ref KdlNode n, string key, scope const(float)[] vals) pure nothrow {
    double[] ds;
    ds.reserve(vals.length);
    foreach (v; vals)
        ds ~= cast(double) v;
    n.props ~= KdlProp(key, KdlValue.fromTuple(ds));
}

void setProp(ref KdlNode n, string key, ref const KdlValue v) pure nothrow {
    foreach (ref p; n.props) {
        if (p.key == key) { p.value = dupVal(v); return; }
    }
    n.props ~= KdlProp(key, dupVal(v));
}

void addArg(ref KdlNode n, string val) pure nothrow {
    n.args ~= KdlArg(KdlValue.fromString(val));
}

void addArg(ref KdlNode n, long val) pure nothrow {
    n.args ~= KdlArg(KdlValue.fromInt(val));
}

void addArg(ref KdlNode n, double val) pure nothrow {
    n.args ~= KdlArg(KdlValue.fromFloat(val));
}

void addArg(ref KdlNode n, bool val) pure nothrow {
    n.args ~= KdlArg(KdlValue.fromBool(val));
}

void addArgTuple(ref KdlNode n, scope const(float)[] vals) pure nothrow {
    double[] ds;
    ds.reserve(vals.length);
    foreach (v; vals)
        ds ~= cast(double) v;
    n.args ~= KdlArg(KdlValue.fromTuple(ds));
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

const(KdlNode)* findChild(ref const KdlNode n, string name) pure nothrow @nogc {
    foreach (ref const c; n.children)
        if (c.name == name)
            return &c;
    return null;
}

const(KdlNode)* findDocNode(ref const KdlDocument doc, string name) pure nothrow @nogc {
    foreach (ref const n; doc.nodes)
        if (n.name == name)
            return &n;
    return null;
}

const(KdlProp)* findProp(ref const KdlNode n, string key) pure nothrow @nogc {
    foreach (ref const p; n.props)
        if (p.key == key)
            return &p;
    return null;
}

bool tryPropStr(ref const KdlNode n, string key, out string val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.kind == KdlValueKind.string_ || p.value.kind == KdlValueKind.ident) {
            val = p.value.strVal;
            return true;
        }
    }
    return false;
}

bool tryPropInt(ref const KdlNode n, string key, out long val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.kind == KdlValueKind.int_) {
            val = p.value.intVal;
            return true;
        }
    }
    return false;
}

bool tryPropFloat(ref const KdlNode n, string key, out float val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.isNumber()) {
            val = p.value.asFloat();
            return true;
        }
    }
    return false;
}

bool tryPropDouble(ref const KdlNode n, string key, out double val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.isNumber()) {
            val = p.value.asDouble();
            return true;
        }
    }
    return false;
}

bool tryPropBool(ref const KdlNode n, string key, out bool val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.kind == KdlValueKind.bool_) {
            val = p.value.boolVal;
            return true;
        }
    }
    return false;
}

bool tryPropTuple(size_t N)(ref const KdlNode n, string key, out float[N] val) pure nothrow @nogc {
    if (auto p = findProp(n, key)) {
        if (p.value.kind == KdlValueKind.tuple && p.value.tupleVals.length == N) {
            foreach (i; 0 .. N)
                val[i] = cast(float) p.value.tupleVals[i];
            return true;
        }
    }
    return false;
}

string propStrOr(ref const KdlNode n, string key, string def = "") pure nothrow @nogc {
    string v;
    return tryPropStr(n, key, v) ? v : def;
}

long propIntOr(ref const KdlNode n, string key, long def = 0) pure nothrow @nogc {
    long v;
    return tryPropInt(n, key, v) ? v : def;
}

float propFloatOr(ref const KdlNode n, string key, float def = 0.0f) pure nothrow @nogc {
    float v;
    return tryPropFloat(n, key, v) ? v : def;
}

bool propBoolOr(ref const KdlNode n, string key, bool def = false) pure nothrow @nogc {
    bool v;
    return tryPropBool(n, key, v) ? v : def;
}

@("kdl_utils.roundTripAndQueries") unittest {
    auto n = makeKdlNode("item");
    addArg(n, "hello");
    addProp(n, "count", cast(long) 42);
    addProp(n, "scale", 1.5);
    addProp(n, "active", true);
    addPropTuple(n, "pos", [1.0f, 2.0f, 3.0f]);

    immutable txt = formatKdlNode(n);
    auto parsed = parseKdlNode(txt);
    assert(parsed.name == "item");
    assert(parsed.args.length == 1 && parsed.args[0].value.strVal == "hello");
    assert(propIntOr(parsed, "count") == 42);
    assert(propFloatOr(parsed, "scale") == 1.5f);
    assert(propBoolOr(parsed, "active") == true);
    float[3] pos;
    assert(tryPropTuple!3(parsed, "pos", pos));
    assert(pos == [1.0f, 2.0f, 3.0f]);
}
