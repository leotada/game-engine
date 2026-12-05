#!/usr/bin/env python3
"""Unified Dawnforge JSON -> KDL migration tool.

Migrates legacy Dawnforge JSON files (or an entire project directory tree) to
canonical KDL:
  - *.scene.json      -> *.dfscene (v1 and v2: cellBounds, assetLinks, chunks, lights, meshes, components)
  - *.prefab.json     -> *.prefab.kdl
  - *.asset.json      -> *.asset.kdl
  - *.splines.json    -> *.splines.kdl
  - *.tune.json       -> *.tune.kdl
  - *.material.json   -> *.material.kdl
  - project.json      -> project.kdl
  - projects.json     -> projects.kdl
  - export_report.json -> export_report.kdl
  - *.meta            -> KDL *.meta (renaming *.asset.json.meta -> *.asset.kdl.meta, etc.)

External JSON standards (*.gltf, dub.json, dub.selections.json, .engine/api.json)
are left untouched.

Usage:
  python3 tools/migrate_json_to_kdl.py <file_or_dir> [--dry-run] [--keep-json]
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import Any


SKIP_DIRS = {".git", "build", ".dub", "node_modules", ".engine", "__pycache__"}

META_RENAMES = (
    (".asset.json.meta", ".asset.kdl.meta"),
    (".splines.json.meta", ".splines.kdl.meta"),
    (".material.json.meta", ".material.kdl.meta"),
    (".prefab.json.meta", ".prefab.kdl.meta"),
    (".scene.json.meta", ".dfscene.meta"),
)


def _kdl_str(s: str) -> str:
    return json.dumps(s, ensure_ascii=False)


def _fmt_num(v: float | int) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    f = float(v)
    if f == 0.0:
        return "0"
    if abs(f - round(f)) < 1e-6:
        return str(int(round(f)))
    return f"{f:.6g}"


def _fmt_tuple(vals: list[float | int]) -> str:
    return "(" + ", ".join(_fmt_num(x) for x in vals) + ")"


def _is_num_tuple(v: Any) -> bool:
    return (
        isinstance(v, list)
        and 2 <= len(v) <= 4
        and all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in v)
    )


def _close_vec(a: list[float], b: list[float], eps: float = 1e-5) -> bool:
    return len(a) == len(b) and all(abs(x - y) <= eps for x, y in zip(a, b))


def _close_float(a: float, b: float, eps: float = 1e-5) -> bool:
    return abs(a - b) <= eps


def _rewrite_ref(p: str) -> str:
    return (
        p.replace(".asset.json", ".asset.kdl")
        .replace(".splines.json", ".splines.kdl")
        .replace(".scene.json", ".dfscene")
        .replace(".prefab.json", ".prefab.kdl")
        .replace(".material.json", ".material.kdl")
        .replace(".tune.json", ".tune.kdl")
    )


def _scalar_to_kdl(v: Any) -> str | None:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return _fmt_num(v)
    if isinstance(v, str):
        return _kdl_str(v)
    if _is_num_tuple(v):
        return _fmt_tuple(v)
    return None


# ---------------------------------------------------------------------------
# Scene / Prefab (*.scene.json -> *.dfscene, *.prefab.json -> *.prefab.kdl)
# ---------------------------------------------------------------------------

def _emit_child_map(lines: list[str], children: dict[str, Any], indent: int) -> None:
    pad = "    " * indent
    for key in sorted(children.keys()):
        val = children[key]
        if isinstance(val, dict):
            props, sub = _split_props_and_children(val)
            head = pad + key + ((" " + " ".join(props)) if props else "")
            if sub:
                lines.append(head + " {")
                _emit_child_map(lines, sub, indent + 1)
                lines.append(pad + "}")
            else:
                lines.append(head)
        elif isinstance(val, list):
            lines.append(pad + key + " {")
            _emit_array_items(lines, val, indent + 1)
            lines.append(pad + "}")
        else:
            s = _scalar_to_kdl(val)
            if s is not None:
                lines.append(f"{pad}{key} {s}")


def _emit_array_items(lines: list[str], arr: list[Any], indent: int) -> None:
    pad = "    " * indent
    for el in arr:
        s = _scalar_to_kdl(el)
        if s is not None:
            lines.append(f"{pad}item {s}")
        elif isinstance(el, dict):
            props, sub = _split_props_and_children(el)
            head = pad + "item" + ((" " + " ".join(props)) if props else "")
            if sub:
                lines.append(head + " {")
                _emit_child_map(lines, sub, indent + 1)
                lines.append(pad + "}")
            else:
                lines.append(head)
        elif isinstance(el, list):
            lines.append(pad + "item {")
            _emit_array_items(lines, el, indent + 1)
            lines.append(pad + "}")


def _split_props_and_children(obj: dict[str, Any]) -> tuple[list[str], dict[str, Any]]:
    props: list[str] = []
    children: dict[str, Any] = {}
    for k in sorted(obj.keys()):
        v = obj[k]
        s = _scalar_to_kdl(v)
        if s is not None:
            props.append(f"{k}={s}")
        elif isinstance(v, (dict, list)):
            children[k] = v
    return props, children


def scene_dict_to_kdl(scene: dict[str, Any]) -> str:
    lines: list[str] = []
    meta = scene.get("meta", {})
    settings = scene.get("settings", {})
    strings = [_rewrite_ref(s) if isinstance(s, str) else s for s in scene.get("strings", [])]

    scene_parts = ["scene"]
    if meta.get("name"):
        scene_parts.append(_kdl_str(str(meta["name"])))
    if meta.get("units", "meters") != "meters":
        scene_parts.append(f'units={_kdl_str(str(meta["units"]))}')
    grav = settings.get("gravity", [0, -9.81, 0])
    if not _close_vec([float(x) for x in grav], [0.0, -9.81, 0.0], 1e-4):
        scene_parts.append(f"gravity={_fmt_tuple(grav)}")
    ibl = settings.get("iblPreset", "procedural_default")
    if ibl and ibl != "procedural_default":
        scene_parts.append(f"ibl={_kdl_str(str(ibl))}")
    if settings.get("lightingPreset"):
        scene_parts.append(f'lighting={_kdl_str(str(settings["lightingPreset"]))}')

    fog = settings.get("fog")
    if fog:
        lines.append(" ".join(scene_parts) + " {")
        fparts = ["    fog"]
        if "enabled" in fog:
            fparts.append(f'enabled={"true" if fog["enabled"] else "false"}')
        if "color" in fog:
            fparts.append(f'color={_fmt_tuple(fog["color"])}')
        for fk in ("density", "heightBase", "heightFalloff", "startDistance", "maxOpacity"):
            if fk in fog:
                fparts.append(f"{fk}={_fmt_num(fog[fk])}")
        lines.append(" ".join(fparts))
        lines.append("}")
    else:
        lines.append(" ".join(scene_parts))

    cb = scene.get("cellBounds")
    if cb:
        lines.append(f'cellBounds min={_fmt_tuple(cb["min"])} max={_fmt_tuple(cb["max"])}')

    for link in scene.get("assetLinks", []):
        p_idx = link.get("path", -1)
        p_str = strings[p_idx] if isinstance(p_idx, int) and 0 <= p_idx < len(strings) else str(p_idx)
        lpart = f'assetLink {_kdl_str(link["guid"])} {_kdl_str(p_str)}'
        if link.get("kind", "model") != "model":
            lpart += f' kind={_kdl_str(link["kind"])}'
        lines.append(lpart)

    chunks = scene.get("chunks")
    if chunks:
        lines.append(
            f'chunks cellSize={_fmt_num(chunks["cellSize"])} '
            f'loadRadius={_fmt_num(chunks["loadRadius"])} '
            f'unloadRadius={_fmt_num(chunks["unloadRadius"])} {{'
        )
        for ch in chunks.get("items", []):
            cx, cz = ch["coord"]
            bmin = _fmt_tuple(ch["bounds"]["min"])
            bmax = _fmt_tuple(ch["bounds"]["max"])
            sp = _kdl_str(_rewrite_ref(ch["scenePath"]))
            line = f"    chunk coord=({cx}, {cz}) min={bmin} max={bmax} scenePath={sp}"
            if ch.get("navmeshPath"):
                line += f' navmeshPath={_kdl_str(ch["navmeshPath"])}'
            lines.append(line)
        lines.append("}")

    for idx, ent in enumerate(scene.get("entities", []), start=1):
        lines.append("")
        eparts = ["entity"]
        raw_name = ent.get("name")
        name = None
        if isinstance(raw_name, int) and 0 <= raw_name < len(strings):
            name = strings[raw_name]
        elif isinstance(raw_name, str) and raw_name:
            name = raw_name
        if name:
            eparts.append(_kdl_str(name))
        eid = ent.get("id", idx)
        if eid != idx:
            eparts.append(f"id={eid}")
        parent = ent.get("parent", 0)
        if parent:
            eparts.append(f"parent={parent}")

        tr = ent.get("transform", {})
        pos = tr.get("pos", [0, 0, 0])
        rot = tr.get("rot", [0, 0, 0, 1])
        scale = tr.get("scale", [1, 1, 1])
        if not _close_vec([float(x) for x in pos], [0.0, 0.0, 0.0]):
            eparts.append(f"pos={_fmt_tuple(pos)}")
        if not _close_vec([float(x) for x in rot], [0.0, 0.0, 0.0, 1.0]):
            eparts.append(f"quat={_fmt_tuple(rot)}")
        if not _close_vec([float(x) for x in scale], [1.0, 1.0, 1.0]):
            eparts.append(f"scale={_fmt_tuple(scale)}")

        body: list[str] = []
        vis = ent.get("visual")
        if vis:
            a_idx = vis.get("asset", -1)
            a_path = strings[a_idx] if isinstance(a_idx, int) and 0 <= a_idx < len(strings) else None
            kind = vis.get("kind", "cube")
            if a_path:
                vparts = [f"mesh {_kdl_str(a_path)}"]
            elif kind in ("cube", "sphere", "plane"):
                vparts = [kind]
            else:
                vparts = [f"visual {kind}"]
            if vis.get("assetGuid"):
                vparts.append(f'guid={_kdl_str(vis["assetGuid"])}')
            he = vis.get("halfExtents")
            if he and not _close_vec([float(x) for x in he], [0.5, 0.5, 0.5]):
                vparts.append(f"halfExtents={_fmt_tuple(he)}")
            body.append("    " + " ".join(vparts))

        mat = ent.get("material")
        if mat:
            mparts = ["material"]
            if mat.get("preset"):
                mparts.append(f'preset={_kdl_str(mat["preset"])}')
            bc = mat.get("baseColor")
            if bc and not _close_vec([float(x) for x in bc], [1.0, 1.0, 1.0]):
                mparts.append(f"baseColor={_fmt_tuple(bc)}")
            if "baseMetalness" in mat and not _close_float(float(mat["baseMetalness"]), 0.0):
                mparts.append(f"baseMetalness={_fmt_num(mat['baseMetalness'])}")
            if "specularRoughness" in mat and not _close_float(float(mat["specularRoughness"]), 0.5):
                mparts.append(f"specularRoughness={_fmt_num(mat['specularRoughness'])}")
            if "flags" in mat and int(mat["flags"]) != 0:
                mparts.append(f"flags={int(mat['flags'])}")
            body.append("    " + " ".join(mparts))

        phys = ent.get("physics")
        if phys:
            motion = phys.get("motion", "static")
            shape = phys.get("shape", "primitive")
            pparts = ["physics", motion]
            if shape != "primitive":
                pparts.append(shape)
            if phys.get("enabled", True) is False:
                pparts.append("enabled=false")
            if "friction" in phys and not _close_float(float(phys["friction"]), 0.5):
                pparts.append(f"friction={_fmt_num(phys['friction'])}")
            if "restitution" in phys and not _close_float(float(phys["restitution"]), 0.0):
                pparts.append(f"restitution={_fmt_num(phys['restitution'])}")
            if "mass" in phys and not _close_float(float(phys["mass"]), 1.0):
                pparts.append(f"mass={_fmt_num(phys['mass'])}")
            if "linearDamping" in phys and not _close_float(float(phys["linearDamping"]), 0.0):
                pparts.append(f"linearDamping={_fmt_num(phys['linearDamping'])}")
            if "angularDamping" in phys and not _close_float(float(phys["angularDamping"]), 0.0):
                pparts.append(f"angularDamping={_fmt_num(phys['angularDamping'])}")
            if "maxHullVertices" in phys and int(phys["maxHullVertices"]) != 64:
                pparts.append(f"maxHullVertices={int(phys['maxHullVertices'])}")
            body.append("    " + " ".join(pparts))

        light = ent.get("light")
        if light:
            lparts = ["light", light.get("type", "directional")]
            if "color" in light:
                lparts.append(f'color={_fmt_tuple(light["color"])}')
            for lk in ("intensity", "range", "innerConeDeg", "outerConeDeg"):
                if lk in light:
                    lparts.append(f"{lk}={_fmt_num(light[lk])}")
            if "castShadows" in light:
                lparts.append(f'shadows={"true" if light["castShadows"] else "false"}')
            body.append("    " + " ".join(lparts))

        comps = ent.get("components", {})
        for cname in sorted(comps.keys()):
            props, children = _split_props_and_children(comps[cname])
            chead = f"    component {_kdl_str(cname)}" + ((" " + " ".join(props)) if props else "")
            if children:
                body.append(chead + " {")
                _emit_child_map(body, children, 2)
                body.append("    }")
            else:
                body.append(chead)

        if body:
            lines.append(" ".join(eparts) + " {")
            lines.extend(body)
            lines.append("}")
        else:
            lines.append(" ".join(eparts))

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Asset (*.asset.json -> *.asset.kdl)
# ---------------------------------------------------------------------------

def asset_dict_to_kdl(d: dict[str, Any]) -> str:
    lines = [
        f'asset format={_kdl_str(d.get("format", "game-engine.asset"))} '
        f'version=2 kind={_kdl_str(d.get("kind", "model"))} {{'
    ]
    meta = d.get("meta", {})
    lines.append(f'    meta name={_kdl_str(meta.get("name", ""))}')

    r = d.get("render", {})
    r_src = r.get("source")
    r_prim = r.get("primitive")
    r_head = "    render" + (f' source={_kdl_str(r_src)}' if r_src else "")
    if r_prim:
        lines.append(r_head + " {")
        dims = r_prim.get("dims", [])
        if _is_num_tuple(dims):
            lines.append(f'        primitive kind={_kdl_str(r_prim["kind"])} dims={_fmt_tuple(dims)}')
        else:
            lines.append(f'        primitive kind={_kdl_str(r_prim["kind"])} {{')
            lines.append("            dims " + " ".join(_fmt_num(x) for x in dims))
            lines.append("        }")
        lines.append("    }")
    else:
        lines.append(r_head)

    mats = d.get("materials", [])
    if mats:
        lines.append("    materials {")
        for m in mats:
            parts: list[str] = []
            for k in sorted(m.keys()):
                v = m[k]
                if k == "albedo" and not v:
                    continue
                if k == "flags" and v == 0:
                    continue
                s = _scalar_to_kdl(v)
                if s is not None:
                    parts.append(f"{k}={s}")
            lines.append("        material" + ((" " + " ".join(parts)) if parts else ""))
        lines.append("    }")

    lods = d.get("lods", [])
    if lods:
        lines.append("    lods {")
        for lod in lods:
            lines.append(
                f'        lod indexOffset={int(lod["indexOffset"])} '
                f'indexCount={int(lod["indexCount"])} error={_fmt_num(lod["error"])}'
            )
        lines.append("    }")

    col = d.get("collision", {})
    if col:
        lines.append("    collision {")
        if "triangleMesh" in col and col["triangleMesh"]:
            lines.append(f'        triangleMesh source={_kdl_str(col["triangleMesh"]["source"])}')
        if "convexHull" in col and col["convexHull"]:
            ch = col["convexHull"]
            lines.append(f'        convexHull maxVertexCount={int(ch.get("maxVertexCount", 64))} {{')
            for pt in ch.get("points", []):
                lines.append(f"            point {_fmt_tuple(pt)}")
            lines.append("        }")
        if "generated" in col and col["generated"]:
            gen = col["generated"]
            lines.append(f'        generated error={_fmt_num(gen["error"])} {{')
            if gen.get("triangles"):
                lines.append("            triangles " + " ".join(str(int(t)) for t in gen["triangles"]))
            if gen.get("hull"):
                lines.append("            hull {")
                for pt in gen["hull"]:
                    lines.append(f"                point {_fmt_tuple(pt)}")
                lines.append("            }")
            lines.append("        }")
        lines.append("    }")

    lines.append("}")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Splines, Tunables, Material, Project, Recent Projects, Export Report, Meta
# ---------------------------------------------------------------------------

def splines_dict_to_kdl(d: dict[str, Any]) -> str:
    lines = [f'splines format={_kdl_str(d.get("format", "game-engine.splines"))} version=1 {{']
    for s in d.get("splines", []):
        lines.append(
            f'    spline {_kdl_str(s["name"])} '
            f'role={_kdl_str(s.get("role", "road"))} '
            f'kind={_kdl_str(s.get("kind", "catmullRom"))} '
            f'closed={"true" if s.get("closed", False) else "false"} '
            f'alpha={_fmt_num(s.get("alpha", 0.5))} '
            f'width={_fmt_num(s.get("width", 8))} '
            f'lanes={int(s.get("lanes", 2))} '
            f'speedLimit={_fmt_num(s.get("speedLimit", 0))} {{'
        )
        for pt in s.get("points", []):
            lines.append(f"        point {_fmt_tuple(pt)}")
        lines.append("    }")
    lines.append("}")
    return "\n".join(lines) + "\n"


def tunables_dict_to_kdl(d: dict[str, Any]) -> str:
    lines: list[str] = []

    def emit(obj: dict[str, Any], indent: int) -> None:
        pad = "    " * indent
        for k in sorted(obj.keys()):
            v = obj[k]
            if isinstance(v, dict):
                props, sub = _split_props_and_children(v)
                head = pad + k + ((" " + " ".join(props)) if props else "")
                if sub:
                    lines.append(head + " {")
                    emit(sub, indent + 1)
                    lines.append(pad + "}")
                else:
                    lines.append(head)
            else:
                s = _scalar_to_kdl(v)
                if s is not None:
                    lines.append(f"{pad}{k} {s}")

    emit(d, 0)
    return "\n".join(lines) + "\n"


def material_dict_to_kdl(d: dict[str, Any]) -> str:
    props, _ = _split_props_and_children(d)
    return "material" + ((" " + " ".join(props)) if props else "") + "\n"


def project_dict_to_kdl(d: dict[str, Any]) -> str:
    start_scene = _rewrite_ref(str(d.get("startScene", "assets/scenes/arena_01.dfscene")))
    return (
        f'project format="game-engine.project" version={int(d.get("version", 1))} '
        f'name={_kdl_str(str(d.get("name", "MyGame")))} '
        f'engineVersion={_kdl_str(str(d.get("engineVersion", "0.1.0")))} '
        f'startScene={_kdl_str(start_scene)} '
        f'compiler={_kdl_str(str(d.get("compiler", "dmd")))}\n'
    )


def recent_projects_dict_to_kdl(d: dict[str, Any]) -> str:
    lines = ["recent {"]
    for p in d.get("recent", []):
        lines.append(f"    project {_kdl_str(str(p))}")
    lines.append("}")
    return "\n".join(lines) + "\n"


def report_dict_to_kdl(report: dict[str, Any]) -> str:
    head = (
        f'report name={_kdl_str(report["name"])} '
        f'rootScene={_kdl_str(_rewrite_ref(report["rootScene"]))} '
        f'cellSize={_fmt_num(report["cellSize"])} '
        f'rootEntities={int(report["rootEntities"])} '
        f'meshes={int(report["meshes"])} '
        f'splines={int(report["splines"])}'
    )
    if report.get("splinesPath"):
        head += f' splinesPath={_kdl_str(_rewrite_ref(report["splinesPath"]))}'
    lines = [head + " {"]
    for ch in report.get("chunks", []):
        cx, cz = ch["coord"]
        sp = _rewrite_ref(ch["scenePath"])
        src = _rewrite_ref(ch.get("sourcePath", sp))
        lines.append(
            f'    chunk coord=({cx}, {cz}) entities={int(ch["entities"])} '
            f'scenePath={_kdl_str(sp)} sourcePath={_kdl_str(src)}'
        )
    for b, cnt in sorted(report.get("biomes", {}).items()):
        lines.append(f"    biome {_kdl_str(b)} count={int(cnt)}")
    for w in report.get("warnings", []):
        lines.append(f"    warning {_kdl_str(w)}")
    lines.append("}")
    return "\n".join(lines) + "\n"


def meta_dict_to_kdl(d: dict[str, Any]) -> str:
    guid = str(d.get("guid", ""))
    importer = str(d.get("importer", "binary"))
    settings = d.get("settings")
    if isinstance(settings, dict) and settings:
        lines = [f"meta guid={_kdl_str(guid)} importer={_kdl_str(importer)} {{", "    settings {"]
        _emit_child_map(lines, settings, 2)
        lines.extend(["    }", "}"])
        return "\n".join(lines) + "\n"
    return f"meta guid={_kdl_str(guid)} importer={_kdl_str(importer)}\n"


# ---------------------------------------------------------------------------
# File / Directory Driver
# ---------------------------------------------------------------------------

def target_path_for(path: Path) -> Path | None:
    s = str(path)
    if s.endswith(".scene.json"):
        return Path(s[: -len(".scene.json")] + ".dfscene")
    if s.endswith(".prefab.json"):
        return Path(s[: -len(".prefab.json")] + ".prefab.kdl")
    if s.endswith(".asset.json"):
        return Path(s[: -len(".asset.json")] + ".asset.kdl")
    if s.endswith(".splines.json"):
        return Path(s[: -len(".splines.json")] + ".splines.kdl")
    if s.endswith(".tune.json"):
        return Path(s[: -len(".tune.json")] + ".tune.kdl")
    if s.endswith(".material.json"):
        return Path(s[: -len(".material.json")] + ".material.kdl")
    if path.name == "project.json":
        return path.with_name("project.kdl")
    if path.name == "projects.json":
        return path.with_name("projects.kdl")
    if path.name == "export_report.json":
        return path.with_name("export_report.kdl")
    if s.endswith(".meta"):
        for old_ext, new_ext in META_RENAMES:
            if s.endswith(old_ext):
                return Path(s[: -len(old_ext)] + new_ext)
        return path
    return None


def convert_file(path: Path, dry_run: bool = False, keep_json: bool = False) -> bool:
    out_path = target_path_for(path)
    if out_path is None:
        return False

    raw = path.read_text(encoding="utf-8")
    if path.suffix == ".meta" and not raw.lstrip().startswith("{"):
        return False  # already KDL

    data = json.loads(raw)
    s = str(path)
    if s.endswith(".scene.json") or s.endswith(".prefab.json"):
        kdl = scene_dict_to_kdl(data)
    elif s.endswith(".asset.json"):
        kdl = asset_dict_to_kdl(data)
    elif s.endswith(".splines.json"):
        kdl = splines_dict_to_kdl(data)
    elif s.endswith(".tune.json"):
        kdl = tunables_dict_to_kdl(data)
    elif s.endswith(".material.json"):
        kdl = material_dict_to_kdl(data)
    elif path.name == "project.json":
        kdl = project_dict_to_kdl(data)
    elif path.name == "projects.json":
        kdl = recent_projects_dict_to_kdl(data)
    elif path.name == "export_report.json":
        kdl = report_dict_to_kdl(data)
    elif s.endswith(".meta"):
        kdl = meta_dict_to_kdl(data)
    else:
        return False

    print(f"{'[dry-run] ' if dry_run else ''}migrate: {path} -> {out_path}")
    if not dry_run:
        out_path.write_text(kdl, encoding="utf-8")
        if not keep_json and out_path != path:
            path.unlink()
    return True


def migrate_path(root: Path, dry_run: bool = False, keep_json: bool = False) -> int:
    if root.is_file():
        return 1 if convert_file(root, dry_run=dry_run, keep_json=keep_json) else 0

    count = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for fn in sorted(filenames):
            p = Path(dirpath) / fn
            if convert_file(p, dry_run=dry_run, keep_json=keep_json):
                count += 1
    return count


def main(argv: list[str]) -> int:
    args = [a for a in argv[1:] if not a.startswith("--")]
    flags = {a for a in argv[1:] if a.startswith("--")}
    if len(args) != 1 or "--help" in flags or "-h" in flags:
        sys.stderr.write("usage: migrate_json_to_kdl.py <file_or_dir> [--dry-run] [--keep-json]\n")
        return 2
    target = Path(args[0])
    if not target.exists():
        sys.stderr.write(f"error: path not found: {target}\n")
        return 1
    n = migrate_path(target, dry_run="--dry-run" in flags, keep_json="--keep-json" in flags)
    print(f"done: {n} file(s) migrated")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
