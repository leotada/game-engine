/// Game engine project configuration and recent projects tracking (KDL).
module engine.project.project;

import std.file : exists, readText, write, mkdirRecurse;
import std.path : buildPath, dirName, expandTilde;
import engine.core.log : info, warn, err;
import engine.scene.kdl : KdlDocument, KdlNode, formatKdl, parseKdl;
import engine.scene.kdl_utils : addArg, addProp, findDocNode, makeKdlNode, tryPropStr;

@safe:

struct ProjectConfig {
    string name = "MyGame";
    string engineVersion = "0.1.0";
    string startScene = "assets/scenes/arena_01.dfscene";
    string compiler = "dmd";
}

void saveProject(string projectKdlPath, const ref ProjectConfig cfg) @trusted {
    KdlNode root = makeKdlNode("project");
    addProp(root, "format", "game-engine.project");
    addProp(root, "version", cast(long) 1);
    addProp(root, "name", cfg.name);
    addProp(root, "engineVersion", cfg.engineVersion);
    addProp(root, "startScene", cfg.startScene);
    addProp(root, "compiler", cfg.compiler);

    KdlDocument doc;
    doc.nodes = [root];

    auto dir = dirName(projectKdlPath);
    if (!exists(dir)) mkdirRecurse(dir);
    write(projectKdlPath, formatKdl(doc));
    info("Project configuration saved: %s", projectKdlPath);
}

bool loadProject(string projectKdlPath, ref ProjectConfig cfg) @trusted {
    if (!exists(projectKdlPath)) return false;

    try {
        string text = readText(projectKdlPath);
        auto doc = parseKdl(text);
        auto root = findDocNode(doc, "project");
        if (root is null) {
            err("Failed to parse project.kdl: missing 'project' node");
            return false;
        }

        string sv;
        if (tryPropStr(*root, "name", sv)) cfg.name = sv;
        if (tryPropStr(*root, "engineVersion", sv)) cfg.engineVersion = sv;
        if (tryPropStr(*root, "startScene", sv)) cfg.startScene = sv;
        if (tryPropStr(*root, "compiler", sv)) cfg.compiler = sv;

        info("Loaded project: %s (startScene: %s)", cfg.name, cfg.startScene);
        return true;
    } catch (Exception e) {
        err("Failed to parse project.kdl: %s", e.msg);
        return false;
    }
}

struct RecentProjectsManager {
    string[] recentPaths;

    private static string configFilePath() @trusted {
        return expandTilde("~/.config/game-engine/projects.kdl");
    }

    void load() @trusted {
        recentPaths.length = 0;
        string path = configFilePath();
        if (!exists(path)) return;

        try {
            string text = readText(path);
            auto doc = parseKdl(text);
            if (auto root = findDocNode(doc, "recent")) {
                foreach (ref const ch; root.children) {
                    if (ch.name == "project" && ch.args.length >= 1)
                        recentPaths ~= ch.args[0].value.strVal;
                }
            }
        } catch (Exception) {}
    }

    void save() @trusted {
        string path = configFilePath();
        try {
            auto dir = dirName(path);
            if (!exists(dir)) mkdirRecurse(dir);

            KdlNode root = makeKdlNode("recent");
            foreach (p; recentPaths) {
                KdlNode item = makeKdlNode("project");
                addArg(item, p);
                root.children ~= item;
            }
            KdlDocument doc;
            doc.nodes = [root];
            write(path, formatKdl(doc));
        } catch (Exception) {}
    }

    void addRecent(string projectPath) {
        string[] next;
        next ~= projectPath;
        foreach (p; recentPaths) {
            if (p != projectPath) next ~= p;
        }
        if (next.length > 10) next = next[0 .. 10];
        recentPaths = next;
        save();
    }

    void removeRecent(string projectPath) {
        string[] next;
        foreach (p; recentPaths) {
            if (p != projectPath) next ~= p;
        }
        recentPaths = next;
        save();
    }
}
