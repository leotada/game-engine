/// Reflection-guided serialization of component POD data to/from KDL.
module engine.reflect.serialize;

import std.algorithm : sort;
import engine.core.strings : StringId, StringTable;
import engine.math.vec : Vec2, Vec3, Vec4;
import engine.math.quat : Quat;
import engine.graphics.types : Color4;
import engine.reflect.attrs;
import engine.reflect.descriptor;
import engine.scene.kdl;
import engine.scene.kdl_utils;

@safe:

/// Maps an entity id stored in an `@entityRef` field while (de)serializing.
alias EntityIdMap = uint delegate(uint id) @safe;

/// Serializes component binary data to a `KdlNode` using its registered TypeDescriptor.
/// `mapEntity` translates `@entityRef` values (scene files store file-local ids); null writes them as they are.
KdlNode serializeComponent(
    ref const TypeRegistry reg,
    ComponentTypeId typeId,
    const(ubyte)[] data,
    ref const StringTable strings,
    scope EntityIdMap mapEntity = null
) {
    return serializeFields(reg, reg.getFields(typeId), data, strings, mapEntity, "component");
}

private KdlNode serializeFields(
    ref const TypeRegistry reg,
    scope const(FieldDescriptor)[] fields,
    const(ubyte)[] data,
    ref const StringTable strings,
    scope EntityIdMap mapEntity,
    string nodeName
) @trusted {
    KdlNode node = makeKdlNode(nodeName);
    foreach (ref const f; fields) {
        if (cast(size_t) f.offset + f.size > data.length) continue;
        immutable fname = strings.get(f.name).idup;
        serializeFieldIntoNode(reg, f, fname, data[f.offset .. f.offset + f.size], strings, mapEntity, node);
    }
    return node;
}

private void serializeFieldIntoNode(
    ref const TypeRegistry reg,
    ref const FieldDescriptor f,
    string fname,
    const(ubyte)[] bytes,
    ref const StringTable strings,
    scope EntityIdMap mapEntity,
    ref KdlNode parent
) @trusted {
    KdlValue val;
    if (serializeScalarOrTuple(f.kind, bytes, strings, mapEntity, val)) {
        parent.props ~= KdlProp(fname, val);
        return;
    }
    if (f.kind == FieldKind.fixedArray) {
        if (f.elemSize == 0) return;
        KdlNode arrNode = makeKdlNode(fname);
        for (size_t o = 0; o + f.elemSize <= bytes.length; o += f.elemSize) {
            KdlNode item = makeKdlNode("item");
            const elemSlice = bytes[o .. o + f.elemSize];
            KdlValue ev;
            if (serializeScalarOrTuple(f.elemKind, elemSlice, strings, mapEntity, ev)) {
                item.args ~= KdlArg(ev);
                arrNode.children ~= item;
            } else if (f.elemKind == FieldKind.struct_ && f.typeIndex != 0) {
                auto nested = serializeFields(reg, reg.getNestedFields(f.typeIndex), elemSlice, strings, mapEntity, "item");
                arrNode.children ~= nested;
            } else {
                return;
            }
        }
        parent.children ~= arrNode;
    } else if (f.kind == FieldKind.struct_) {
        if (f.typeIndex == 0) return;
        parent.children ~= serializeFields(reg, reg.getNestedFields(f.typeIndex), bytes, strings, mapEntity, fname);
    }
}

private bool serializeScalarOrTuple(
    FieldKind kind,
    const(ubyte)[] bytes,
    ref const StringTable strings,
    scope EntityIdMap mapEntity,
    out KdlValue result
) @trusted {
    const(ubyte)* ptr = bytes.ptr;

    static KdlValue floats(const(ubyte)* p, size_t n) {
        auto v = cast(const(float)*) p;
        double[] ds;
        ds.reserve(n);
        foreach (i; 0 .. n) ds ~= cast(double) v[i];
        return KdlValue.fromTuple(ds);
    }

    switch (kind) {
        case FieldKind.f32: result = KdlValue.fromFloat(cast(double) *cast(const(float)*) ptr); return true;
        case FieldKind.f64: result = KdlValue.fromFloat(*cast(const(double)*) ptr); return true;
        case FieldKind.i8: result = KdlValue.fromInt(cast(long) *cast(const(byte)*) ptr); return true;
        case FieldKind.i16: result = KdlValue.fromInt(cast(long) *cast(const(short)*) ptr); return true;
        case FieldKind.i32: result = KdlValue.fromInt(cast(long) *cast(const(int)*) ptr); return true;
        case FieldKind.i64: result = KdlValue.fromInt(*cast(const(long)*) ptr); return true;
        case FieldKind.u8: result = KdlValue.fromInt(cast(long) *ptr); return true;
        case FieldKind.u16: result = KdlValue.fromInt(cast(long) *cast(const(ushort)*) ptr); return true;
        case FieldKind.u32: result = KdlValue.fromInt(cast(long) *cast(const(uint)*) ptr); return true;
        case FieldKind.u64: result = KdlValue.fromInt(cast(long) *cast(const(ulong)*) ptr); return true;
        case FieldKind.bool_: result = KdlValue.fromBool(*cast(const(bool)*) ptr); return true;
        case FieldKind.vec2: result = floats(ptr, 2); return true;
        case FieldKind.vec3: result = floats(ptr, 3); return true;
        case FieldKind.vec4:
        case FieldKind.color: result = floats(ptr, 4); return true;
        case FieldKind.quat:
            auto q = cast(const(Quat)*) ptr;
            result = KdlValue.fromTuple([cast(double) q.x, cast(double) q.y, cast(double) q.z, cast(double) q.w]);
            return true;
        case FieldKind.stringId:
            result = KdlValue.fromString(strings.get(*cast(const(StringId)*) ptr).idup);
            return true;
        case FieldKind.enum_:
            switch (bytes.length) {
                case 1: result = KdlValue.fromInt(cast(long) *ptr); return true;
                case 2: result = KdlValue.fromInt(cast(long) *cast(const(ushort)*) ptr); return true;
                case 4: result = KdlValue.fromInt(cast(long) *cast(const(int)*) ptr); return true;
                case 8: result = KdlValue.fromInt(*cast(const(long)*) ptr); return true;
                default: return false;
            }
        case FieldKind.entityRef:
            immutable id = *cast(const(uint)*) ptr;
            result = KdlValue.fromInt(cast(long)(mapEntity is null ? id : mapEntity(id)));
            return true;
        case FieldKind.assetRef:
            result = KdlValue.fromInt(cast(long) *cast(const(uint)*) ptr);
            return true;
        default:
            return false;
    }
}

/// Deserializes KDL node data into a component memory buffer, falling back to defaults for missing fields.
/// `mapEntity` translates `@entityRef` values (file-local to live ids); null stores them as they are.
void deserializeComponent(
    ref const TypeRegistry reg,
    ComponentTypeId typeId,
    ref const(KdlNode) node,
    ubyte[] outData,
    ref StringTable strings,
    scope EntityIdMap mapEntity = null
) {
    auto defs = reg.getDefaults(typeId);
    if (defs.length > 0 && outData.length >= defs.length)
        outData[0 .. defs.length] = defs[];
    deserializeFields(reg, reg.getFields(typeId), node, outData, strings, mapEntity);
}

private const(FieldDescriptor)* findTargetField(
    return scope const(FieldDescriptor)[] fields,
    string key,
    ref const StringTable strings
) @safe {
    foreach (ref const f; fields) {
        if (strings.get(f.name) == key)
            return &f;
        if (!f.attrs.formerlyNamed.isNull() && strings.get(f.attrs.formerlyNamed) == key)
            return &f;
    }
    return null;
}

private void deserializeFields(
    ref const TypeRegistry reg,
    scope const(FieldDescriptor)[] fields,
    ref const(KdlNode) node,
    ubyte[] outData,
    ref StringTable strings,
    scope EntityIdMap mapEntity
) @trusted {
    foreach (ref const p; node.props) {
        auto tf = findTargetField(fields, p.key, strings);
        if (tf is null) continue;
        immutable size_t start = tf.offset;
        if (start + tf.size > outData.length) continue;
        deserializeValue(tf.kind, p.value, outData[start .. start + tf.size], strings, mapEntity);
    }

    foreach (ref const child; node.children) {
        auto tf = findTargetField(fields, child.name, strings);
        if (tf is null) continue;
        immutable size_t start = tf.offset;
        if (start + tf.size > outData.length) continue;
        deserializeChildField(reg, *tf, child, outData[start .. start + tf.size], strings, mapEntity);
    }
}

private void deserializeChildField(
    ref const TypeRegistry reg,
    ref const FieldDescriptor f,
    ref const(KdlNode) child,
    ubyte[] dst,
    ref StringTable strings,
    scope EntityIdMap mapEntity
) @trusted {
    if (child.args.length == 1 && child.props.length == 0 && child.children.length == 0) {
        deserializeValue(f.kind, child.args[0].value, dst, strings, mapEntity);
        return;
    }
    if (f.kind == FieldKind.vec2 || f.kind == FieldKind.vec3 || f.kind == FieldKind.vec4
        || f.kind == FieldKind.color || f.kind == FieldKind.quat) {
        throw new Exception("expected numeric tuple for vector field");
    } else if (f.kind == FieldKind.fixedArray && f.elemSize > 0) {
        size_t o = 0;
        foreach (ref const item; child.children) {
            if (item.name != "item") continue;
            if (o + f.elemSize > dst.length) break;
            if (f.elemKind == FieldKind.struct_) {
                deserializeFields(reg, reg.getNestedFields(f.typeIndex), item, dst[o .. o + f.elemSize], strings, mapEntity);
            } else if (item.args.length >= 1) {
                deserializeValue(f.elemKind, item.args[0].value, dst[o .. o + f.elemSize], strings, mapEntity);
            }
            o += f.elemSize;
        }
    } else if (f.kind == FieldKind.struct_) {
        deserializeFields(reg, reg.getNestedFields(f.typeIndex), child, dst, strings, mapEntity);
    }
}

private void deserializeValue(
    FieldKind kind,
    ref const(KdlValue) val,
    ubyte[] dst,
    ref StringTable strings,
    scope EntityIdMap mapEntity
) @trusted {
    ubyte* ptr = dst.ptr;

    static void floats(ref const KdlValue v, ubyte* p, size_t count) {
        if (v.kind != KdlValueKind.tuple || v.tupleVals.length < count)
            throw new Exception("expected numeric tuple for vector field");
        foreach (i; 0 .. count)
            (cast(float*) p)[i] = cast(float) v.tupleVals[i];
    }

    switch (kind) {
        case FieldKind.f32: if (val.isNumber()) *cast(float*) ptr = val.asFloat(); break;
        case FieldKind.f64: if (val.isNumber()) *cast(double*) ptr = val.asDouble(); break;
        case FieldKind.i8:
        case FieldKind.u8: if (val.kind == KdlValueKind.int_) *ptr = cast(ubyte) val.intVal; break;
        case FieldKind.i16:
        case FieldKind.u16: if (val.kind == KdlValueKind.int_) *cast(ushort*) ptr = cast(ushort) val.intVal; break;
        case FieldKind.i32:
        case FieldKind.u32: if (val.kind == KdlValueKind.int_) *cast(uint*) ptr = cast(uint) val.intVal; break;
        case FieldKind.i64:
        case FieldKind.u64: if (val.kind == KdlValueKind.int_) *cast(long*) ptr = val.intVal; break;
        case FieldKind.bool_:
            if (val.kind == KdlValueKind.bool_) *cast(bool*) ptr = val.boolVal;
            break;
        case FieldKind.vec2: floats(val, ptr, 2); break;
        case FieldKind.vec3: floats(val, ptr, 3); break;
        case FieldKind.vec4:
        case FieldKind.color: floats(val, ptr, 4); break;
        case FieldKind.quat:
            if (val.kind != KdlValueKind.tuple || val.tupleVals.length < 4)
                throw new Exception("expected numeric tuple for quat field");
            auto q = cast(Quat*) ptr;
            q.x = cast(float) val.tupleVals[0];
            q.y = cast(float) val.tupleVals[1];
            q.z = cast(float) val.tupleVals[2];
            q.w = cast(float) val.tupleVals[3];
            break;
        case FieldKind.stringId:
            if (val.kind == KdlValueKind.string_ || val.kind == KdlValueKind.ident)
                *cast(StringId*) ptr = strings.intern(val.strVal);
            break;
        case FieldKind.enum_:
            if (val.kind != KdlValueKind.int_) break;
            switch (dst.length) {
                case 1: *ptr = cast(ubyte) val.intVal; break;
                case 2: *cast(ushort*) ptr = cast(ushort) val.intVal; break;
                case 4: *cast(uint*) ptr = cast(uint) val.intVal; break;
                case 8: *cast(long*) ptr = val.intVal; break;
                default: break;
            }
            break;
        case FieldKind.entityRef:
            if (val.kind == KdlValueKind.int_)
                *cast(uint*) ptr = mapEntity is null ? cast(uint) val.intVal : mapEntity(cast(uint) val.intVal);
            break;
        case FieldKind.assetRef:
            if (val.kind == KdlValueKind.int_) *cast(uint*) ptr = cast(uint) val.intVal;
            break;
        default: break;
    }
}

@trusted unittest {
    static struct Config {
        float speed = 10.0f;
        Vec3 direction = Vec3(0, 1, 0);
        bool enabled = true;
        @formerlyNamed("oldTag") StringId tag;
    }

    StringTable strings;
    TypeRegistry reg;
    immutable typeId = reg.register!Config(strings);

    Config cfg;
    cfg.speed = 42.5f;
    cfg.direction = Vec3(1, 2, 3);
    cfg.enabled = false;
    cfg.tag = strings.intern("hero");

    ubyte[] asBytes(T)(ref T val) @trusted {
        auto p = cast(ubyte*) &val;
        return p[0 .. T.sizeof];
    }

    auto kdlNode = serializeComponent(reg, typeId, asBytes(cfg), strings);
    assert(propFloatOr(kdlNode, "speed") == 42.5f);
    assert(propBoolOr(kdlNode, "enabled", true) == false);
    float[3] dir;
    assert(tryPropTuple!3(kdlNode, "direction", dir) && dir == [1.0f, 2.0f, 3.0f]);
    assert(propStrOr(kdlNode, "tag") == "hero");

    auto parsed = parseKdlNode(`component speed=99.0 oldTag="migrated" direction=(4.0, 5.0, 6.0)`);
    Config restored;
    deserializeComponent(reg, typeId, parsed, asBytes(restored), strings);
    assert(restored.speed == 99.0f);
    assert(restored.direction == Vec3(4, 5, 6));
    assert(restored.enabled == true);
    assert(strings.get(restored.tag) == "migrated");
}

version (unittest) {
    private enum SmallKind : ubyte { a, b, c }
    private enum WideKind : ulong { x = 1, y = 0x1_0000_0001 }
    private struct SerInner { float a = 1; StringId tag; SmallKind[3] kinds; }
    private struct SerOuter {
        SmallKind kind = SmallKind.a;
        ubyte n1 = 11, n2 = 22, n3 = 33;
        WideKind wide = WideKind.x;
        SerInner inner;
        int[4] arr = [1, 2, 3, 4];
        SerInner[2] pair;
        ulong big = 0;
        @entityRef uint target = uint.max;
        @entityRef uint lastRef = 7;
    }
}

@("serialize: enum sizes, nested structs, fixed arrays and entity refs round-trip")
@trusted unittest {
    StringTable strings;
    TypeRegistry reg;
    immutable tid = reg.register!SerOuter(strings);
    static ubyte[] raw(T)(ref T v) { return (cast(ubyte*) &v)[0 .. T.sizeof]; }

    SerOuter o;
    o.kind = SmallKind.c;
    o.wide = WideKind.y;
    o.inner.a = 9;
    o.inner.tag = strings.intern("tag");
    o.inner.kinds = [SmallKind.b, SmallKind.c, SmallKind.a];
    o.arr = [9, 8, -7, 6];
    o.pair[1].a = 5;
    o.big = ulong.max;
    o.target = 41;

    auto kdlNode = serializeComponent(reg, tid, raw(o), strings);
    assert(propIntOr(kdlNode, "kind") == 2);
    auto text = parseKdlNode(formatKdlNode(kdlNode));
    SerOuter back;
    deserializeComponent(reg, tid, text, raw(back), strings);
    assert(back.kind == SmallKind.c && back.n1 == 11 && back.n2 == 22 && back.n3 == 33);
    assert(back.wide == WideKind.y && back.inner == o.inner && back.arr == o.arr && back.pair == o.pair);
    assert(back.big == ulong.max && back.target == 41);

    auto partial = parseKdlNode("component kind=1 {\n    arr { item 100 }\n    inner a=3\n}");
    SerOuter p;
    deserializeComponent(reg, tid, partial, raw(p), strings);
    assert(p.kind == SmallKind.b && p.n1 == 11 && p.n2 == 22 && p.n3 == 33);
    assert(p.arr == [100, 2, 3, 4] && p.inner.a == 3 && p.inner.kinds == SerInner.init.kinds);

    auto mapped = serializeComponent(reg, tid, raw(o), strings, (uint id) => id == 41 ? 2 : 0);
    assert(propIntOr(mapped, "target") == 2 && propIntOr(mapped, "lastRef") == 0);
    SerOuter live;
    deserializeComponent(reg, tid, mapped, raw(live), strings, (uint id) => id == 2 ? 900 : uint.max);
    assert(live.target == 900 && live.lastRef == uint.max);
}

@("registry: a stale type is hidden and re-registered with the new layout; name collisions are rejected")
@safe unittest {
    struct V1 { static struct Health { int hp = 100; } }
    struct V2 { static struct Health { int hp = 100; int shield = 7; float[3] extra = [1, 2, 3]; } }
    StringTable strings;
    TypeRegistry reg;
    immutable a = reg.register!(V1.Health)(strings);
    bool threw;
    try reg.register!(V2.Health)(strings);
    catch (Exception) threw = true;
    assert(threw);

    reg.markStale(a);
    assert(reg.find("Health", strings) == invalidComponentTypeId);
    immutable b = reg.register!(V2.Health)(strings);
    assert(b == a && reg.getType(b).size == V2.Health.sizeof);
    assert(reg.getFields(b).length == 3 && reg.getDefaults(b).length == V2.Health.sizeof);
    assert(reg.find("Health", strings) == b);
}
