// lint:allow(no-format-in-hotpath): dev-only live IPC reflection/tunable set handler
/// Reflection-driven component field and `TunableRegistry` mutation for `df live set`.
module engine.devtools.live_ipc_set;

@safe:

version (Posix) {
    version (NoLiveIpc) {
        enum bool LIVE_IPC_SET_ENABLED = false;
    } else version (StaticSDLDeps) {
        enum bool LIVE_IPC_SET_ENABLED = false;
    } else version (DawnforgeLiveIpc) {
        enum bool LIVE_IPC_SET_ENABLED = true;
    } else debug {
        enum bool LIVE_IPC_SET_ENABLED = true;
    } else {
        enum bool LIVE_IPC_SET_ENABLED = false;
    }
} else {
    enum bool LIVE_IPC_SET_ENABLED = false;
}

static if (LIVE_IPC_SET_ENABLED):

import std.conv : to;
import std.format : format;
import std.math : isFinite, isNaN;
import std.string : icmp, indexOf, split, strip;

import engine.core.strings : StringId;
import engine.ecs.store : EntityId, noEntity;
import engine.math.quat : Quat;
import engine.math.vec : Vec3;
import engine.reflect.descriptor :
    ComponentTypeId, FieldDescriptor, FieldKind, invalidComponentTypeId;
import engine.runtime.components : Name;
import engine.runtime.game_app : GameApp;

bool applyLiveSet(
    ref GameApp game,
    string entitySpec,
    string fieldSpec,
    string valueSpec,
    out string summary,
    out string errMsg
) @trusted {
    if (fieldSpec.length == 0) {
        errMsg = "empty field specifier";
        return false;
    }

    immutable bool explicitTunable = entitySpec.length == 0
        || entitySpec == "tunable"
        || entitySpec == "@tunable"
        || entitySpec == "tunables";

    if (explicitTunable) {
        return applyTunableSet(game, fieldSpec, valueSpec, summary, errMsg);
    }

    immutable EntityId eid = resolveEntity(game, entitySpec);
    if (eid == noEntity) {
        if (!game.tunables.findKey(fieldSpec).isNull) {
            return applyTunableSet(game, fieldSpec, valueSpec, summary, errMsg);
        }
        errMsg = "entity not found: `" ~ entitySpec ~ "`";
        return false;
    }

    immutable dotIdx = fieldSpec.indexOf('.');
    if (dotIdx <= 0 || dotIdx + 1 >= fieldSpec.length) {
        errMsg = "expected <Component>.<field>, got `" ~ fieldSpec ~ "`";
        return false;
    }

    immutable compName = fieldSpec[0 .. dotIdx];
    immutable memberPath = fieldSpec[dotIdx + 1 .. $];

    immutable ComponentTypeId tid = findComponentType(game, compName);
    if (tid == invalidComponentTypeId) {
        errMsg = "unknown component `" ~ compName ~ "`";
        return false;
    }

    ubyte[] compBytes = game.world.rawGet(tid, eid);
    if (compBytes.length == 0) {
        errMsg = "entity `" ~ entitySpec ~ "` does not have component `" ~ compName ~ "`";
        return false;
    }

    if (!setReflectedFieldPath(game, tid, compBytes, memberPath, valueSpec, errMsg)) {
        return false;
    }

    summary = "set " ~ entitySpec ~ " " ~ fieldSpec ~ " = " ~ valueSpec;
    return true;
}

private bool applyTunableSet(
    ref GameApp game,
    string key,
    string valueSpec,
    out string summary,
    out string errMsg
) @safe {
    immutable s = valueSpec.strip();
    if (s == "true" || s == "false") {
        game.tunables.setBool(key, s == "true");
        summary = "set tunable " ~ key ~ " = " ~ s;
        return true;
    }

    float[4] vecVals = 0;
    size_t vecCount = 0;
    if (parseFloatTuple(s, vecVals, vecCount) && vecCount >= 2) {
        if (!game.tunables.setVector(key, vecVals[0 .. vecCount])) {
            errMsg = "tunable vector supports 1..4 components";
            return false;
        }
        summary = "set tunable " ~ key ~ " = " ~ s;
        return true;
    }

    float fVal = 0;
    if (!parseFiniteFloat(s, fVal)) {
        errMsg = "tunable value must be bool, number, or 2..4 float tuple; got `" ~ valueSpec ~ "`";
        return false;
    }
    game.tunables.setNumber(key, fVal);
    summary = "set tunable " ~ key ~ " = " ~ s;
    return true;
}

private EntityId resolveEntity(ref GameApp game, string spec) @trusted {
    if (spec.length == 0)
        return noEntity;

    if (spec[0] == '#') {
        uint rawId = 0;
        if (parseUintStr(spec[1 .. $], rawId) && game.world.alive(rawId))
            return rawId;
        return noEntity;
    }

    foreach (e; game.world.query!Name()) {
        if (!game.world.alive(e))
            continue;
        immutable n = game.world.get!Name(e);
        if (!n.id.isNull && game.world.strings.get(n.id) == spec)
            return e;
    }

    uint numericId = 0;
    if (parseUintStr(spec, numericId) && game.world.alive(numericId))
        return numericId;
    return noEntity;
}

private ComponentTypeId findComponentType(ref GameApp game, string name) @trusted {
    immutable exact = game.world.types.find(name, game.world.strings);
    if (exact != invalidComponentTypeId)
        return exact;
    foreach (i, ref const t; game.world.types.types) {
        if (!t.stale && icmp(game.world.strings.get(t.qualifiedName), name) == 0)
            return cast(ComponentTypeId) i;
    }
    return invalidComponentTypeId;
}

private bool setReflectedFieldPath(
    ref GameApp game,
    ComponentTypeId tid,
    ubyte[] compBytes,
    string memberPath,
    string valueSpec,
    out string errMsg
) @trusted {
    const(FieldDescriptor)[] fields = game.world.types.getFields(tid);
    size_t baseOffset = 0;
    auto parts = memberPath.split('.');

    foreach (pi, part; parts) {
        const(FieldDescriptor)* found = null;
        foreach (ref const f; fields) {
            if (game.world.strings.get(f.name) == part) {
                found = &f;
                break;
            }
            if (!f.attrs.formerlyNamed.isNull() && game.world.strings.get(f.attrs.formerlyNamed) == part) {
                found = &f;
                break;
            }
        }
        if (found is null) {
            errMsg = "unknown field `" ~ part ~ "`";
            return false;
        }
        if (found.attrs.readOnly) {
            errMsg = "field `" ~ part ~ "` is @readOnly";
            return false;
        }
        immutable size_t off = baseOffset + found.offset;
        if (off + found.size > compBytes.length) {
            errMsg = "field `" ~ part ~ "` out of component bounds";
            return false;
        }

        if (pi + 1 < parts.length) {
            if (found.kind != FieldKind.struct_ || found.typeIndex == 0) {
                errMsg = "field `" ~ part ~ "` is not a nested struct";
                return false;
            }
            baseOffset = off;
            fields = game.world.types.getNestedFields(found.typeIndex);
            continue;
        }

        return writeReflectedValue(
            game, *found, found.kind, compBytes[off .. off + found.size], valueSpec, errMsg);
    }

    errMsg = "empty field path";
    return false;
}

private bool writeReflectedValue(
    ref GameApp game,
    ref const FieldDescriptor f,
    FieldKind kind,
    ubyte[] dst,
    string valueSpec,
    out string errMsg
) @trusted {
    immutable s = valueSpec.strip();

    bool checkRange(double v) {
        if (!isNaN(f.attrs.rangeMin) && v < f.attrs.rangeMin) {
            errMsg = format("value %s below @range min %s", v, f.attrs.rangeMin);
            return false;
        }
        if (!isNaN(f.attrs.rangeMax) && v > f.attrs.rangeMax) {
            errMsg = format("value %s above @range max %s", v, f.attrs.rangeMax);
            return false;
        }
        return true;
    }

    ubyte* ptr = dst.ptr;
    final switch (kind) {
        case FieldKind.unknown:
        case FieldKind.struct_:
            errMsg = "cannot assign directly to struct or unknown field";
            return false;

        case FieldKind.f32:
            float v = 0;
            if (!parseFiniteFloat(s, v)) { errMsg = "expected float"; return false; }
            if (!checkRange(v)) return false;
            *cast(float*) ptr = v;
            return true;

        case FieldKind.f64:
            double v = 0;
            if (!parseFiniteDouble(s, v)) { errMsg = "expected double"; return false; }
            if (!checkRange(v)) return false;
            *cast(double*) ptr = v;
            return true;

        case FieldKind.i8:
            long v = 0;
            if (!parseLongStr(s, v) || v < byte.min || v > byte.max) { errMsg = "expected i8"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(byte*) ptr = cast(byte) v;
            return true;

        case FieldKind.i16:
            long v = 0;
            if (!parseLongStr(s, v) || v < short.min || v > short.max) { errMsg = "expected i16"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(short*) ptr = cast(short) v;
            return true;

        case FieldKind.i32:
            long v = 0;
            if (!parseLongStr(s, v) || v < int.min || v > int.max) { errMsg = "expected i32"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(int*) ptr = cast(int) v;
            return true;

        case FieldKind.i64:
            long v = 0;
            if (!parseLongStr(s, v)) { errMsg = "expected i64"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(long*) ptr = v;
            return true;

        case FieldKind.u8:
            ulong v = 0;
            if (!parseUlongStr(s, v) || v > ubyte.max) { errMsg = "expected u8"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *ptr = cast(ubyte) v;
            return true;

        case FieldKind.u16:
            ulong v = 0;
            if (!parseUlongStr(s, v) || v > ushort.max) { errMsg = "expected u16"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(ushort*) ptr = cast(ushort) v;
            return true;

        case FieldKind.u32:
        case FieldKind.entityRef:
        case FieldKind.assetRef:
            ulong v = 0;
            if (!parseUlongStr(s, v) || v > uint.max) { errMsg = "expected u32"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(uint*) ptr = cast(uint) v;
            return true;

        case FieldKind.u64:
            ulong v = 0;
            if (!parseUlongStr(s, v)) { errMsg = "expected u64"; return false; }
            if (!checkRange(cast(double) v)) return false;
            *cast(ulong*) ptr = v;
            return true;

        case FieldKind.bool_:
            if (s == "true" || s == "1") { *cast(bool*) ptr = true; return true; }
            if (s == "false" || s == "0") { *cast(bool*) ptr = false; return true; }
            errMsg = "expected bool (true/false)";
            return false;

        case FieldKind.vec2:
            return writeFloatVector(s, dst, 2, errMsg, &checkRange);

        case FieldKind.vec3:
            return writeFloatVector(s, dst, 3, errMsg, &checkRange);

        case FieldKind.vec4:
        case FieldKind.color:
            return writeFloatVector(s, dst, 4, errMsg, &checkRange);

        case FieldKind.quat:
            float[4] vals = 0;
            size_t count = 0;
            if (!parseFloatTuple(s, vals, count)) {
                errMsg = "expected 4-tuple (x,y,z,w) or 3-tuple Euler degrees (px,py,rz)";
                return false;
            }
            if (count == 3) {
                *cast(Quat*) ptr = Quat.fromEulerYXZ(Vec3(vals[0], vals[1], vals[2]));
                return true;
            }
            if (count == 4) {
                *cast(Quat*) ptr = Quat(vals[0], vals[1], vals[2], vals[3]);
                return true;
            }
            errMsg = "quat requires 3 (Euler deg) or 4 (xyzw) components";
            return false;

        case FieldKind.stringId:
            *cast(StringId*) ptr = game.world.strings.intern(s);
            return true;

        case FieldKind.enum_:
            long v = 0;
            if (!parseLongStr(s, v)) { errMsg = "expected integer enum value"; return false; }
            switch (dst.length) {
                case 1: *ptr = cast(ubyte) v; return true;
                case 2: *cast(ushort*) ptr = cast(ushort) v; return true;
                case 4: *cast(int*) ptr = cast(int) v; return true;
                case 8: *cast(long*) ptr = v; return true;
                default: errMsg = "unsupported enum size"; return false;
            }

        case FieldKind.fixedArray:
            if (f.elemSize == 0) { errMsg = "invalid fixedArray element size"; return false; }
            string inner = s;
            if (inner.length >= 2 && ((inner[0] == '[' && inner[$ - 1] == ']')
                    || (inner[0] == '(' && inner[$ - 1] == ')'))) {
                inner = inner[1 .. $ - 1];
            }
            auto items = inner.split(',');
            if (items.length != f.arrayLen) {
                errMsg = format("expected %s array elements, got %s", f.arrayLen, items.length);
                return false;
            }
            foreach (idx, item; items) {
                immutable off = idx * f.elemSize;
                if (off + f.elemSize > dst.length) break;
                if (!writeReflectedValue(game, f, f.elemKind, dst[off .. off + f.elemSize], item, errMsg))
                    return false;
            }
            return true;
    }
}

private bool writeFloatVector(
    string s,
    ubyte[] dst,
    size_t expected,
    out string errMsg,
    scope bool delegate(double) @safe checkRange
) @trusted {
    float[4] vals = 0;
    size_t count = 0;
    if (!parseFloatTuple(s, vals, count) || count != expected) {
        errMsg = format("expected %s-component float vector", expected);
        return false;
    }
    foreach (i; 0 .. expected) {
        if (!checkRange(vals[i]))
            return false;
    }
    auto fp = cast(float*) dst.ptr;
    foreach (i; 0 .. expected)
        fp[i] = vals[i];
    return true;
}

private bool parseFloatTuple(string s, ref float[4] vals, out size_t count) pure @safe {
    string inner = s.strip();
    if (inner.length >= 2 && ((inner[0] == '(' && inner[$ - 1] == ')')
            || (inner[0] == '[' && inner[$ - 1] == ']'))) {
        inner = inner[1 .. $ - 1].strip();
    }
    if (inner.length == 0)
        return false;
    auto parts = inner.split(',');
    if (parts.length == 0 || parts.length > 4)
        return false;
    foreach (i, part; parts) {
        float v = 0;
        if (!parseFiniteFloat(part.strip(), v))
            return false;
        vals[i] = v;
    }
    count = parts.length;
    return true;
}

private bool parseFiniteFloat(string s, out float v) pure @safe {
    if (s.length == 0) return false;
    try {
        v = s.to!float();
        return isFinite(v);
    } catch (Exception) {
        return false;
    }
}

private bool parseFiniteDouble(string s, out double v) pure @safe {
    if (s.length == 0) return false;
    try {
        v = s.to!double();
        return isFinite(v);
    } catch (Exception) {
        return false;
    }
}

private bool parseLongStr(string s, out long v) pure @safe {
    if (s.length == 0) return false;
    try {
        v = s.to!long();
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseUlongStr(string s, out ulong v) pure @safe {
    if (s.length == 0) return false;
    try {
        v = s.to!ulong();
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseUintStr(string s, out uint v) pure @safe {
    if (s.length == 0) return false;
    try {
        v = s.to!uint();
        return true;
    } catch (Exception) {
        return false;
    }
}
