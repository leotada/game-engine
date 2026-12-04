/// Recursive KDL <-> JSON conversion for `SceneComponentData` (`component` nodes).
///
/// Top-level scalar properties and 2–4 numeric tuples stay inline (`key=val`,
/// `key=(x, y, z)`). Nested objects become child nodes (`key prop=val ...`)
/// and arrays (empty, 1-element, 5+ elements, or containing objects/strings/arrays)
/// become child blocks with `item` entries (`channels { item from=(...) to=(...) }`).
module engine.scene.scene_kdl_json;

import std.algorithm : sort;
import std.json : JSONType, JSONValue;

import engine.scene.kdl;

@safe:

/// Convert a KDL scalar or 2–4 numeric tuple into a `JSONValue`.
JSONValue kdlValueToJson(const ref KdlValue v) @trusted {
    final switch (v.kind) {
        case KdlValueKind.string_:
        case KdlValueKind.ident:
            return JSONValue(v.strVal);
        case KdlValueKind.int_:
            return JSONValue(v.intVal);
        case KdlValueKind.float_:
            return JSONValue(v.floatVal);
        case KdlValueKind.bool_:
            return JSONValue(v.boolVal);
        case KdlValueKind.tuple:
            JSONValue[] arr;
            foreach (d; v.tupleVals)
                arr ~= JSONValue(d);
            return JSONValue(arr);
    }
}

/// Convert a JSON scalar or 2–4 numeric array into a `KdlValue`; returns false for objects/other arrays.
bool jsonToKdlValue(const ref JSONValue j, out KdlValue val) @trusted {
    switch (j.type) {
        case JSONType.string:
            val = KdlValue.fromString(j.str);
            return true;
        case JSONType.integer:
            val = KdlValue.fromInt(j.integer);
            return true;
        case JSONType.uinteger:
            val = KdlValue.fromInt(cast(long) j.uinteger);
            return true;
        case JSONType.float_:
            val = KdlValue.fromFloat(j.floating);
            return true;
        case JSONType.true_:
            val = KdlValue.fromBool(true);
            return true;
        case JSONType.false_:
            val = KdlValue.fromBool(false);
            return true;
        case JSONType.array:
            if (j.array.length >= 2 && j.array.length <= 4) {
                double[] ds;
                foreach (ref el; j.array) {
                    if (el.type == JSONType.float_) ds ~= el.floating;
                    else if (el.type == JSONType.integer) ds ~= cast(double) el.integer;
                    else if (el.type == JSONType.uinteger) ds ~= cast(double) el.uinteger;
                    else return false;
                }
                val = KdlValue.fromTuple(ds);
                return true;
            }
            return false;
        default:
            return false;
    }
}

/// Parse a `component` node's properties and child nodes into a JSON object, recording source spans.
JSONValue parseComponentJsonNode(const ref KdlNode node, string spanPrefix, ref SourceSpan[string] propSpans) @trusted {
    JSONValue obj = JSONValue(string[string].init);
    foreach (ref const p; node.props) {
        propSpans[spanPrefix ~ "." ~ p.key] = p.valueSpan;
        obj[p.key] = kdlValueToJson(p.value);
    }
    foreach (ref const child; node.children) {
        immutable childPrefix = spanPrefix ~ "." ~ child.name;
        propSpans[childPrefix] = child.span;
        obj[child.name] = parseComponentChildJson(child, childPrefix, propSpans);
    }
    return obj;
}

private JSONValue parseComponentChildJson(const ref KdlNode node, string spanPrefix,
                                          ref SourceSpan[string] propSpans) @trusted {
    if (node.args.length == 1 && node.props.length == 0 && node.children.length == 0)
        return kdlValueToJson(node.args[0].value);

    if (node.args.length == 0 && node.props.length == 0) {
        bool allItems = true;
        foreach (ref const c; node.children) {
            if (c.name != "item") {
                allItems = false;
                break;
            }
        }
        if (allItems) {
            JSONValue[] arr;
            arr.reserve(node.children.length);
            foreach (ref const item; node.children)
                arr ~= parseComponentChildJson(item, spanPrefix ~ "[]", propSpans);
            return JSONValue(arr);
        }
    }

    return parseComponentJsonNode(node, spanPrefix, propSpans);
}

/// Build a `component "<typeName>" ...` KDL node from a `JSONValue` object, including nested objects/arrays.
KdlNode buildComponentJsonNode(string typeName, const ref JSONValue data) @trusted {
    KdlNode n;
    n.name = "component";
    n.args ~= KdlArg(KdlValue.fromString(typeName));
    if (data.type == JSONType.object)
        populateKdlFromJsonObject(n, data);
    return n;
}

private void populateKdlFromJsonObject(ref KdlNode node, const ref JSONValue obj) @trusted {
    auto keys = obj.object.keys;
    keys.sort();
    foreach (k; keys) {
        const v = obj.object[k];
        KdlValue val;
        if (jsonToKdlValue(v, val)) {
            node.props ~= KdlProp(k, val);
        } else if (v.type == JSONType.array) {
            KdlNode arrNode;
            arrNode.name = k;
            populateKdlArrayItems(arrNode, v);
            node.children ~= arrNode;
        } else if (v.type == JSONType.object) {
            KdlNode childNode;
            childNode.name = k;
            populateKdlFromJsonObject(childNode, v);
            node.children ~= childNode;
        }
    }
}

private void populateKdlArrayItems(ref KdlNode parent, const ref JSONValue arr) @trusted {
    foreach (ref const el; arr.array) {
        KdlNode item;
        item.name = "item";
        KdlValue iv;
        if (jsonToKdlValue(el, iv)) {
            item.args ~= KdlArg(iv);
            parent.children ~= item;
        } else if (el.type == JSONType.object) {
            populateKdlFromJsonObject(item, el);
            parent.children ~= item;
        } else if (el.type == JSONType.array) {
            populateKdlArrayItems(item, el);
            parent.children ~= item;
        }
    }
}

@("sceneKdlJson.nestedArraysAndObjects")
@trusted unittest {
    import std.json : parseJSON;
    import engine.scene.scene_kdl : parseSceneKdl, sceneToKdl;

    immutable kdl =
`scene "terrain_test"

entity "Terrain" {
    component "viatura.terrain" baseSurface="grass" cellSize=2.0 origin=(-150, 0, -150) {
        channels {
            item depth=3.2 from=(-1500, 0, -850) halfWidth=22 to=(1500, 0, -850)
        }
        hills {
            item center=(134, 0, -40) height=8.0 radius=42
            item center=(-80, 0, 70) height=4.0 radius=25
        }
        holes
        zones {
            item max=(8, 0, 140) min=(-8, 0, -140) surface="asphalt_dry"
        }
        meta {
            nested flag=true {
                tags {
                    item "rural"
                    item "dirt"
                }
            }
        }
    }
}
`;
    auto sf = parseSceneKdl(kdl);
    assert(sf.entities.length == 1);
    assert(sf.entities[0].customComponents.length == 1);
    const data = sf.entities[0].customComponents[0].data;
    assert(data["baseSurface"].str == "grass");
    assert(data["channels"].array.length == 1);
    assert(data["channels"].array[0]["halfWidth"].integer == 22);
    assert(data["hills"].array.length == 2);
    assert(data["holes"].array.length == 0);
    assert(data["zones"].array[0]["surface"].str == "asphalt_dry");
    assert(data["meta"]["nested"]["flag"].boolean == true);
    assert(data["meta"]["nested"]["tags"].array.length == 2);
    assert(data["meta"]["nested"]["tags"].array[1].str == "dirt");

    immutable outKdl = sceneToKdl(sf);
    auto reparsed = parseSceneKdl(outKdl);
    assert(sceneToKdl(reparsed) == outKdl);
    assert(reparsed.entities[0].customComponents[0].data == parseJSON(data.toString()));
}
