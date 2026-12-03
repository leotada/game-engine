/// Reflection-driven schema extractor, validation table, and compact LLM/CLI reference.
///
/// Builds `SchemaTable` from compile-time struct UDAs (`@range`, `@choices`,
/// `@tooltip`, `@hide`) and runtime `TypeRegistry` descriptors so scene
/// validation (`validateScene`) and `df scene schema` share one source of truth.
module engine.reflect.schema;

import std.algorithm : canFind;
import std.array : appender, Appender;
import std.conv : to;
import std.format : formattedWrite;
import std.json : JSONType, JSONValue, toJSON;
import std.math : isFinite, isNaN;
import engine.core.strings : StringTable;
import engine.math.quat : Quat;
import engine.math.vec : Vec2, Vec3, Vec4;
import engine.graphics.types : Color4;
import engine.reflect.attrs : choices, hide, range, tooltip;
import engine.reflect.descriptor : ComponentTypeId, FieldDescriptor, FieldKind, TypeRegistry;

@safe:

struct FieldSchema {
    string name;
    FieldKind kind = FieldKind.unknown;
    string typeName;
    bool hasRange = false;
    float rangeMin = float.nan;
    float rangeMax = float.nan;
    string[] choices;
    string tooltip;
    string defaultValue;
    bool hidden = false;
}

struct ComponentSchema {
    string name;
    string kdlNode;
    FieldSchema[] fields;
}

struct SchemaValidationIssue {
    string field;
    string message;
}

struct SchemaTable {
    ComponentSchema[] components;

    const(ComponentSchema)* findComponent(string nameOrNode) const pure nothrow @nogc {
        foreach (ref c; components) {
            if (c.name == nameOrNode || (c.kdlNode.length > 0 && c.kdlNode == nameOrNode))
                return &c;
        }
        return null;
    }

    const(FieldSchema)* findField(string compName, string fieldName) const pure nothrow @nogc {
        auto c = findComponent(compName);
        if (c is null)
            return null;
        foreach (ref f; c.fields) {
            if (f.name == fieldName)
                return &f;
        }
        return null;
    }
}

// ---------------------------------------------------------------------------
// Compile-time struct introspection
// ---------------------------------------------------------------------------

/// Extract a `ComponentSchema` from a D struct `T` using its fields, `.init` defaults, and UDAs.
ComponentSchema describeStructSchema(T)(string name = "", string kdlNode = "") {
    static assert(is(T == struct), "describeStructSchema requires a struct type");
    ComponentSchema cs;
    cs.name = name.length > 0 ? name : __traits(identifier, T);
    cs.kdlNode = kdlNode;

    static foreach (memberName; __traits(allMembers, T)) {
        static if (isSchemaField!(T, memberName)) {
            cs.fields ~= describeStructField!(T, memberName)();
        }
    }
    return cs;
}

private template isSchemaField(T, string member) {
    static if (__traits(compiles, {
        auto x = __traits(getMember, T.init, member);
    })) {
        alias M = typeof(__traits(getMember, T.init, member));
        enum isSchemaField = !is(M == function)
            && !is(M == void)
            && !__traits(isStaticFunction, __traits(getMember, T, member))
            && (__traits(getMember, T.init, member).offsetof == __traits(getMember, T.init, member).offsetof);
    } else {
        enum isSchemaField = false;
    }
}

private FieldSchema describeStructField(T, string memberName)() {
    FieldSchema fs;
    fs.name = memberName;
    alias F = typeof(__traits(getMember, T.init, memberName));
    fs.kind = deduceSchemaFieldKind!F;
    fs.typeName = schemaTypeName!F;
    fs.defaultValue = formatDefaultValue!F(__traits(getMember, T.init, memberName));

    static if (is(F == enum)) {
        string[] enumVals;
        static foreach (em; __traits(allMembers, F))
            enumVals ~= em;
        fs.choices = enumVals;
    }

    static foreach (attr; __traits(getAttributes, __traits(getMember, T, memberName))) {
        static if (is(typeof(attr) == range)) {
            fs.hasRange = true;
            fs.rangeMin = attr.min;
            fs.rangeMax = attr.max;
        } else static if (is(typeof(attr) == choices)) {
            string[] cvals;
            foreach (v; attr.values)
                cvals ~= v;
            fs.choices = cvals;
        } else static if (is(typeof(attr) == tooltip)) {
            fs.tooltip = attr.text;
        } else static if (is(attr == hide)) {
            fs.hidden = true;
        }
    }
    return fs;
}

private template deduceSchemaFieldKind(F) {
    static if (is(F == float)) enum deduceSchemaFieldKind = FieldKind.f32;
    else static if (is(F == double)) enum deduceSchemaFieldKind = FieldKind.f64;
    else static if (is(F == byte)) enum deduceSchemaFieldKind = FieldKind.i8;
    else static if (is(F == short)) enum deduceSchemaFieldKind = FieldKind.i16;
    else static if (is(F == int)) enum deduceSchemaFieldKind = FieldKind.i32;
    else static if (is(F == long)) enum deduceSchemaFieldKind = FieldKind.i64;
    else static if (is(F == ubyte)) enum deduceSchemaFieldKind = FieldKind.u8;
    else static if (is(F == ushort)) enum deduceSchemaFieldKind = FieldKind.u16;
    else static if (is(F == uint)) enum deduceSchemaFieldKind = FieldKind.u32;
    else static if (is(F == ulong)) enum deduceSchemaFieldKind = FieldKind.u64;
    else static if (is(F == bool)) enum deduceSchemaFieldKind = FieldKind.bool_;
    else static if (is(F == Vec2)) enum deduceSchemaFieldKind = FieldKind.vec2;
    else static if (is(F == Vec3)) enum deduceSchemaFieldKind = FieldKind.vec3;
    else static if (is(F == Vec4)) enum deduceSchemaFieldKind = FieldKind.vec4;
    else static if (is(F == Quat)) enum deduceSchemaFieldKind = FieldKind.quat;
    else static if (is(F == Color4)) enum deduceSchemaFieldKind = FieldKind.color;
    else static if (is(F == string)) enum deduceSchemaFieldKind = FieldKind.stringId;
    else static if (is(F == enum)) enum deduceSchemaFieldKind = FieldKind.enum_;
    else static if (is(F : E[N], E, size_t N)) {
        static if (is(E == float) && N == 4) enum deduceSchemaFieldKind = FieldKind.color;
        else static if (is(E == float) && N == 3) enum deduceSchemaFieldKind = FieldKind.vec3;
        else enum deduceSchemaFieldKind = FieldKind.fixedArray;
    } else static if (is(F == struct)) enum deduceSchemaFieldKind = FieldKind.struct_;
    else enum deduceSchemaFieldKind = FieldKind.unknown;
}

private string schemaTypeName(F)() {
    static if (is(F == float) || is(F == double)) return "float";
    else static if (is(F == int) || is(F == long) || is(F == short) || is(F == byte)) return "int";
    else static if (is(F == uint) || is(F == ulong) || is(F == ushort) || is(F == ubyte)) return "uint";
    else static if (is(F == bool)) return "bool";
    else static if (is(F == string)) return "string";
    else static if (is(F == Vec2)) return "vec2";
    else static if (is(F == Vec3) || is(F == float[3])) return "vec3";
    else static if (is(F == Vec4) || is(F == Color4) || is(F == float[4])) return "vec4";
    else static if (is(F == Quat)) return "quat";
    else static if (is(F == enum)) return "enum";
    else return F.stringof;
}

private string formatDefaultValue(F)(F val) {
    static if (is(F == float) || is(F == double)) {
        return formatCompactNum(cast(double) val);
    } else static if (is(F == bool)) {
        return val ? "true" : "false";
    } else static if (is(F == int) || is(F == long) || is(F == uint) || is(F == ulong)
            || is(F == short) || is(F == ushort) || is(F == byte) || is(F == ubyte)) {
        return val.to!string;
    } else static if (is(F == string)) {
        return `"` ~ val ~ `"`;
    } else static if (is(F == float[3])) {
        return "(" ~ formatCompactNum(val[0]) ~ ", " ~ formatCompactNum(val[1]) ~ ", " ~ formatCompactNum(val[2]) ~ ")";
    } else static if (is(F == float[4])) {
        return "(" ~ formatCompactNum(val[0]) ~ ", " ~ formatCompactNum(val[1]) ~ ", " ~ formatCompactNum(val[2]) ~ ", " ~ formatCompactNum(val[3]) ~ ")";
    } else static if (is(F == Vec3)) {
        return "(" ~ formatCompactNum(val.x) ~ ", " ~ formatCompactNum(val.y) ~ ", " ~ formatCompactNum(val.z) ~ ")";
    } else static if (is(F == Vec2)) {
        return "(" ~ formatCompactNum(val.x) ~ ", " ~ formatCompactNum(val.y) ~ ")";
    } else static if (is(F == enum)) {
        return val.to!string;
    } else {
        return "";
    }
}

private string formatCompactNum(double d) {
    if (isNaN(d) || !isFinite(d)) return "0";
    if (d == 0.0) return "0";
    immutable asInt = cast(long) d;
    if (d == cast(double) asInt && d >= -9e15 && d <= 9e15)
        return asInt.to!string;
    auto app = appender!string();
    app.formattedWrite("%.6g", d);
    return app.data;
}

// ---------------------------------------------------------------------------
// Runtime TypeRegistry -> SchemaTable
// ---------------------------------------------------------------------------

/// Append schemas from runtime-registered components in `reg` (skips duplicates by name).
void appendRegistrySchemas(ref SchemaTable table, ref const TypeRegistry reg, ref const StringTable strings) {
    foreach (i, ref const td; reg.types) {
        if (td.stale)
            continue;
        immutable name = strings.get(td.qualifiedName).idup;
        if (table.findComponent(name) !is null)
            continue;
        ComponentSchema cs;
        cs.name = name;
        cs.kdlNode = "component \"" ~ name ~ "\"";
        foreach (ref const fd; reg.getFields(cast(ComponentTypeId) i)) {
            FieldSchema fs;
            fs.name = strings.get(fd.name).idup;
            fs.kind = fd.kind;
            fs.typeName = fieldKindTypeName(fd.kind);
            fs.hidden = fd.attrs.hidden;
            if (!isNaN(fd.attrs.rangeMin) && !isNaN(fd.attrs.rangeMax)) {
                fs.hasRange = true;
                fs.rangeMin = fd.attrs.rangeMin;
                fs.rangeMax = fd.attrs.rangeMax;
            }
            if (!fd.attrs.tooltip.isNull)
                fs.tooltip = strings.get(fd.attrs.tooltip).idup;
            cs.fields ~= fs;
        }
        table.components ~= cs;
    }
}

private string fieldKindTypeName(FieldKind kind) pure nothrow @nogc {
    final switch (kind) {
        case FieldKind.unknown:    return "unknown";
        case FieldKind.f32:
        case FieldKind.f64:        return "float";
        case FieldKind.i8:
        case FieldKind.i16:
        case FieldKind.i32:
        case FieldKind.i64:        return "int";
        case FieldKind.u8:
        case FieldKind.u16:
        case FieldKind.u32:
        case FieldKind.u64:        return "uint";
        case FieldKind.bool_:      return "bool";
        case FieldKind.vec2:       return "vec2";
        case FieldKind.vec3:       return "vec3";
        case FieldKind.vec4:       return "vec4";
        case FieldKind.quat:       return "quat";
        case FieldKind.color:      return "color";
        case FieldKind.stringId:   return "string";
        case FieldKind.enum_:      return "enum";
        case FieldKind.entityRef:  return "entityRef";
        case FieldKind.assetRef:   return "assetRef";
        case FieldKind.fixedArray: return "array";
        case FieldKind.struct_:    return "struct";
    }
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

bool validateFloatRange(const ref FieldSchema f, float val, out string reason) {
    if (isNaN(val) || !isFinite(val)) {
        reason = "must be a finite number";
        return false;
    }
    if (f.hasRange && (val < f.rangeMin || val > f.rangeMax)) {
        reason = "expected [" ~ formatCompactNum(f.rangeMin) ~ ".." ~ formatCompactNum(f.rangeMax) ~ "]";
        return false;
    }
    return true;
}

bool validateVecRange(const ref FieldSchema f, scope const(float)[] vals, out string reason) {
    foreach (v; vals) {
        if (!validateFloatRange(f, v, reason))
            return false;
    }
    return true;
}

bool validateChoice(const ref FieldSchema f, string val, out string reason) {
    if (f.choices.length == 0)
        return true;
    if (!f.choices.canFind(val)) {
        string joined;
        foreach (i, c; f.choices) {
            if (i > 0) joined ~= "|";
            joined ~= c;
        }
        reason = "expected one of (" ~ joined ~ "), got '" ~ val ~ "'";
        return false;
    }
    return true;
}

/// Validate a custom component's JSON object against its reflected `ComponentSchema`.
SchemaValidationIssue[] validateCustomComponentJson(const ref ComponentSchema schema, ref const JSONValue obj) @trusted {
    SchemaValidationIssue[] issues;
    if (obj.type != JSONType.object) {
        issues ~= SchemaValidationIssue("", schema.name ~ " must be an object");
        return issues;
    }
    foreach (key, val; obj.object) {
        const(FieldSchema)* fs = null;
        foreach (ref f; schema.fields) {
            if (f.name == key) {
                fs = &f;
                break;
            }
        }
        if (fs is null) {
            issues ~= SchemaValidationIssue(key, "unknown field '" ~ key ~ "' on " ~ schema.name);
            continue;
        }
        if (fs.hasRange) {
            if (val.type == JSONType.float_ || val.type == JSONType.integer || val.type == JSONType.uinteger) {
                float fv = val.type == JSONType.float_
                    ? cast(float) val.floating
                    : (val.type == JSONType.integer ? cast(float) val.integer : cast(float) val.uinteger);
                string reason;
                if (!validateFloatRange(*fs, fv, reason))
                    issues ~= SchemaValidationIssue(key, key ~ "=" ~ formatCompactNum(fv) ~ ": " ~ reason);
            }
        }
    }
    return issues;
}

// ---------------------------------------------------------------------------
// Compact LLM / CLI Reference Output
// ---------------------------------------------------------------------------

/// Emit concise KDL grammar + reflected component/field schema reference.
string formatSchemaReference(const ref SchemaTable table, string filter = "") {
    auto app = appender!string();
    if (filter.length == 0) {
        app.put(
`KDL Scene Format (*.dfscene):
  scene "<name>" [ibl=<preset>] [lighting=<preset>] [units=<str>] [gravity=(x,y,z)]
  entity "<name>" [pos=(x,y,z)] [rot=(p,y,r)|quat=(x,y,z,w)] [scale=(x,y,z)] [parent=<name|id>] { ... }
  Children: mesh "<asset>" | cube|sphere|plane [halfExtents=(x,y,z)] | material [preset="<name>"] [...] |
            physics [enabled=bool] [motion] [shape] [...] | light [type] [...] | component "<Type>" ...
  Comments: // ...   Tuples: (x, y, z)   No commas between properties.

`);
    }

    foreach (ref cs; table.components) {
        if (filter.length > 0 && cs.name != filter && cs.kdlNode != filter)
            continue;
        app.put(cs.name);
        if (cs.kdlNode.length > 0) {
            app.put(" [node: ");
            app.put(cs.kdlNode);
            app.put(']');
        }
        app.put(":\n");
        foreach (ref f; cs.fields) {
            if (f.hidden)
                continue;
            app.put("  ");
            app.put(f.name);
            app.put(": ");
            app.put(f.typeName);
            if (f.choices.length > 0) {
                app.put(" (");
                foreach (i, c; f.choices) {
                    if (i > 0) app.put('|');
                    app.put(c);
                }
                app.put(')');
            }
            if (f.hasRange) {
                app.put(" [");
                app.put(formatCompactNum(f.rangeMin));
                app.put("..");
                app.put(formatCompactNum(f.rangeMax));
                app.put(']');
            }
            if (f.defaultValue.length > 0) {
                app.put(" = ");
                app.put(f.defaultValue);
            }
            app.put('\n');
        }
    }
    return app.data;
}

/// Emit machine-readable JSON schema for `df scene schema --json`.
string schemaTableToJson(const ref SchemaTable table) @trusted {
    JSONValue[] comps;
    foreach (ref cs; table.components) {
        JSONValue[] flds;
        foreach (ref f; cs.fields) {
            JSONValue fo = JSONValue(string[string].init);
            fo["name"] = JSONValue(f.name);
            fo["type"] = JSONValue(f.typeName);
            if (f.hasRange) {
                fo["min"] = JSONValue(f.rangeMin);
                fo["max"] = JSONValue(f.rangeMax);
            }
            if (f.choices.length > 0) {
                JSONValue[] ch;
                foreach (c; f.choices) ch ~= JSONValue(c);
                fo["choices"] = JSONValue(ch);
            }
            if (f.defaultValue.length > 0)
                fo["default"] = JSONValue(f.defaultValue);
            flds ~= fo;
        }
        JSONValue co = JSONValue(string[string].init);
        co["name"] = JSONValue(cs.name);
        if (cs.kdlNode.length > 0)
            co["kdlNode"] = JSONValue(cs.kdlNode);
        co["fields"] = JSONValue(flds);
        comps ~= co;
    }
    JSONValue root = JSONValue(string[string].init);
    root["components"] = JSONValue(comps);
    return toJSON(root);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("reflect.schemaDescribeAndValidate") unittest {
    static struct SampleMat {
        @range(0.0f, 1.0f) float specularRoughness = 0.5f;
        @choices(["static", "dynamic", "kinematic"]) string motion = "static";
        @hide uint internalFlags = 0;
    }

    auto cs = describeStructSchema!SampleMat("SampleMat", "material");
    assert(cs.fields.length == 3);
    assert(cs.fields[0].hasRange && cs.fields[0].rangeMin == 0.0f && cs.fields[0].rangeMax == 1.0f);
    assert(cs.fields[0].defaultValue == "0.5");
    assert(cs.fields[1].choices == ["static", "dynamic", "kinematic"]);
    assert(cs.fields[2].hidden);

    string reason;
    assert(validateFloatRange(cs.fields[0], 0.5f, reason));
    assert(!validateFloatRange(cs.fields[0], 1.5f, reason));
    assert(validateChoice(cs.fields[1], "dynamic", reason));
    assert(!validateChoice(cs.fields[1], "flying", reason));

    SchemaTable tbl;
    tbl.components ~= cs;
    immutable txt = formatSchemaReference(tbl);
    assert(txt.canFind("specularRoughness"));
    assert(txt.canFind("[0..1]"));
    assert(!txt.canFind("internalFlags"));
}
