/// KDL serialization and persistence for dock layouts.
module engine.ui.dock.layout_kdl;

import engine.scene.kdl : KdlDocument, KdlNode, formatKdl, parseKdl;
import engine.scene.kdl_utils : addArg, addProp, findChild, findDocNode, makeKdlNode,
    propFloatOr, propIntOr, propStrOr;
import engine.ui.dock.dock_space;

@safe:

/// Serialize dock space layout into a KDL string.
string serializeDockLayout(in DockSpace dock) {
    if (dock.root == 0) return "";

    float rootW = dock.node(dock.root).width;
    float rootH = dock.node(dock.root).height;
    KdlNode rootObj = makeKdlNode("layout");
    addProp(rootObj, "version", cast(long) 1);
    addProp(rootObj, "root", cast(long) dock.root);
    addProp(rootObj, "width", cast(double)(rootW > 0 ? rootW : 1024.0f));
    addProp(rootObj, "height", cast(double)(rootH > 0 ? rootH : 768.0f));

    foreach (uint i; 1 .. dock.MAX_NODES) {
        if (!dock.pool[i].inUse) continue;
        const n = &dock.pool[i];
        KdlNode nodeObj = makeKdlNode("node");
        addProp(nodeObj, "index", cast(long) i);
        addProp(nodeObj, "id", cast(long) n.id);
        addProp(nodeObj, "ratio", cast(double) n.splitRatio);
        addProp(nodeObj, "childA", cast(long) n.childA);
        addProp(nodeObj, "childB", cast(long) n.childB);

        final switch (n.kind) {
            case DockKind.leaf:
                addProp(nodeObj, "kind", "leaf");
                addProp(nodeObj, "active", cast(long) n.activeTab);
                if (n.tabCount > 0) {
                    KdlNode tabsNode = makeKdlNode("tabs");
                    foreach (t; 0 .. n.tabCount) {
                        KdlNode tn = makeKdlNode("tab");
                        addArg(tn, n.getTab(t).idup);
                        tabsNode.children ~= tn;
                    }
                    nodeObj.children ~= tabsNode;
                }
                break;
            case DockKind.splitHorizontal:
                addProp(nodeObj, "kind", "splitH");
                break;
            case DockKind.splitVertical:
                addProp(nodeObj, "kind", "splitV");
                break;
        }
        rootObj.children ~= nodeObj;
    }

    KdlDocument doc;
    doc.nodes = [rootObj];
    return formatKdl(doc);
}

/// Deserialize dock space layout from KDL.
bool deserializeDockLayout(ref DockSpace dock, string kdlStr) {
    if (kdlStr.length == 0) return false;

    try {
        auto doc = parseKdl(kdlStr);
        auto rootObj = findDocNode(doc, "layout");
        if (rootObj is null) return false;

        foreach (uint i; 1 .. dock.MAX_NODES)
            dock.pool[i].inUse = false;

        foreach (ref const item; rootObj.children) {
            if (item.name != "node") continue;
            long idxLong = propIntOr(item, "index", 0);
            if (idxLong <= 0 || idxLong >= dock.MAX_NODES) continue;

            auto n = &dock.pool[cast(uint) idxLong];
            n.inUse = true;
            n.id = cast(uint) propIntOr(item, "id", 0);
            n.splitRatio = propFloatOr(item, "ratio", 0.5f);
            n.childA = cast(uint) propIntOr(item, "childA", 0);
            n.childB = cast(uint) propIntOr(item, "childB", 0);

            string kindStr = propStrOr(item, "kind", "leaf");
            if (kindStr == "splitH") {
                n.kind = DockKind.splitHorizontal;
            } else if (kindStr == "splitV") {
                n.kind = DockKind.splitVertical;
            } else {
                n.kind = DockKind.leaf;
                n.tabCount = 0;
                n.activeTab = cast(uint) propIntOr(item, "active", 0);
                if (auto tabsNode = findChild(item, "tabs")) {
                    foreach (ref const t; tabsNode.children) {
                        if (t.name == "tab" && t.args.length >= 1)
                            n.addTab(t.args[0].value.strVal);
                    }
                }
            }
        }

        float w = propFloatOr(*rootObj, "width", 1024.0f);
        float h = propFloatOr(*rootObj, "height", 768.0f);
        long rootId = propIntOr(*rootObj, "root", 0);
        if (rootId > 0) {
            dock.setRoot(cast(uint) rootId);
            dock.computeLayout(0, 0, w, h);
        }

        return true;
    } catch (Exception) {
        return false;
    }
}

unittest {
    DockSpace original;
    original.initDefaultLayout(1024, 768);

    string kdl = serializeDockLayout(original);
    assert(kdl.length > 50);

    DockSpace restored;
    assert(deserializeDockLayout(restored, kdl));
    assert(restored.root == original.root);
    assert(restored.node(restored.root).kind == original.node(original.root).kind);

    uint origCenter = original.findLeafAt(500, 200);
    uint restCenter = restored.findLeafAt(500, 200);
    assert(restCenter != 0);
    assert(restored.node(restCenter).getTab(0) == original.node(origCenter).getTab(0));
}
