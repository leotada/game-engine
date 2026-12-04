#!/usr/bin/env python3
"""Serialize game-engine.scene JSON dicts to Dawnforge KDL (`*.dfscene`) and convert legacy JSON files.

Usage:
  python3 tools/scene_kdl_writer.py <in.scene.json> <out.dfscene>
"""
from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any


def _kdl_str(s: str) -> str:
    out = ['"']
    for ch in s:
        if ch == '\\':
            out.append('\\\\')
        elif ch == '"':
            out.append('\\"')
        elif ch == '\n':
            out.append('\\n')
        elif ch == '\r':
            out.append('\\r')
        elif ch == '\t':
            out.append('\\t')
        else:
            out.append(ch)
    out.append('"')
    return ''.join(out)


def _fmt_num(v: int | float) -> str:
    if isinstance(v, bool):
        return 'true' if v else 'false'
    if isinstance(v, int):
        return str(v)
    if abs(v) < 1e-12:
        return '0'
    if v.is_integer() and abs(v) < 1e12:
        return str(int(v))
    return f"{v:.9g}"


def _is_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _is_num_tuple(v: Any) -> bool:
    return isinstance(v, list) and 2 <= len(v) <= 4 and all(_is_num(x) for x in v)


def _fmt_tuple(vals: list[int | float]) -> str:
    return '(' + ', '.join(_fmt_num(x) for x in vals) + ')'


def _fmt_scalar_or_tuple(v: Any) -> str | None:
    if isinstance(v, bool):
        return 'true' if v else 'false'
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return _fmt_num(v)
    if isinstance(v, str):
        return _kdl_str(v)
    if _is_num_tuple(v):
        return _fmt_tuple(v)
    return None


def _emit_props_and_children(lines: list[str], obj: dict[str, Any], indent: int) -> tuple[list[str], list[tuple[str, Any]]]:
    props: list[str] = []
    children: list[tuple[str, Any]] = []
    for k in sorted(obj.keys()):
        v = obj[k]
        if v is None:
            continue
        fv = _fmt_scalar_or_tuple(v)
        if fv is not None:
            props.append(f"{k}={fv}")
        elif isinstance(v, (list, dict)):
            children.append((k, v))
    return props, children


def _emit_array_block(lines: list[str], key: str, arr: list[Any], depth: int) -> None:
    pad = '    ' * depth
    if not arr:
        lines.append(f"{pad}{key}")
        return
    lines.append(f"{pad}{key} {{")
    ip = '    ' * (depth + 1)
    for el in arr:
        fv = _fmt_scalar_or_tuple(el)
        if fv is not None:
            lines.append(f"{ip}item {fv}")
        elif isinstance(el, dict):
            props, sub = _emit_props_and_children(lines, el, depth + 1)
            head = f"{ip}item" + ((' ' + ' '.join(props)) if props else '')
            if sub:
                lines.append(head + ' {')
                _emit_child_map(lines, sub, depth + 2)
                lines.append(f"{ip}}}")
            else:
                lines.append(head)
        elif isinstance(el, list):
            _emit_array_block(lines, 'item', el, depth + 1)
    lines.append(f"{pad}}}")


def _emit_child_map(lines: list[str], children: list[tuple[str, Any]], depth: int) -> None:
    pad = '    ' * depth
    for k, v in children:
        if isinstance(v, list):
            _emit_array_block(lines, k, v, depth)
        elif isinstance(v, dict):
            props, sub = _emit_props_and_children(lines, v, depth)
            head = f"{pad}{k}" + ((' ' + ' '.join(props)) if props else '')
            if sub:
                lines.append(head + ' {')
                _emit_child_map(lines, sub, depth + 1)
                lines.append(f"{pad}}}")
            else:
                lines.append(head)


def _close_float(a: float, b: float, eps: float = 1e-6) -> bool:
    return abs(a - b) <= eps


def _close_vec(a: list[float], b: list[float], eps: float = 1e-6) -> bool:
    return len(a) == len(b) and all(_close_float(x, y, eps) for x, y in zip(a, b))


def scene_dict_to_kdl(scene: dict[str, Any]) -> str:
    lines: list[str] = []
    meta = scene.get("meta", {})
    settings = scene.get("settings", {})
    strings = scene.get("strings", [])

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
    lines.append(' '.join(scene_parts))

    for idx, ent in enumerate(scene.get("entities", []), start=1):
        lines.append('')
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
            kind = vis.get("kind", "cube")
            vparts = [kind if kind in ("cube", "sphere", "plane") else f"visual {kind}"]
            he = vis.get("halfExtents")
            if he and not _close_vec([float(x) for x in he], [0.5, 0.5, 0.5]):
                vparts.append(f"halfExtents={_fmt_tuple(he)}")
            body.append("    " + ' '.join(vparts))

        mat = ent.get("material")
        if mat:
            mparts = ["material"]
            bc = mat.get("baseColor")
            if bc and not _close_vec([float(x) for x in bc], [1.0, 1.0, 1.0]):
                mparts.append(f"baseColor={_fmt_tuple(bc)}")
            if "baseMetalness" in mat and not _close_float(float(mat["baseMetalness"]), 0.0):
                mparts.append(f"baseMetalness={_fmt_num(mat['baseMetalness'])}")
            if "specularRoughness" in mat and not _close_float(float(mat["specularRoughness"]), 0.5):
                mparts.append(f"specularRoughness={_fmt_num(mat['specularRoughness'])}")
            if "flags" in mat and int(mat["flags"]) != 0:
                mparts.append(f"flags={int(mat['flags'])}")
            body.append("    " + ' '.join(mparts))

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
            body.append("    " + ' '.join(pparts))

        comps = ent.get("components", {})
        for cname in sorted(comps.keys()):
            cdata = comps[cname]
            props, children = _emit_props_and_children(body, cdata, 1)
            chead = f"    component {_kdl_str(cname)}" + ((' ' + ' '.join(props)) if props else '')
            if children:
                body.append(chead + " {")
                _emit_child_map(body, children, 2)
                body.append("    }")
            else:
                body.append(chead)

        if body:
            lines.append(' '.join(eparts) + " {")
            lines.extend(body)
            lines.append("}")
        else:
            lines.append(' '.join(eparts))

    return '\n'.join(lines) + '\n'


def write_dfscene(scene: dict[str, Any], out_path: str | Path) -> None:
    text = scene_dict_to_kdl(scene)
    Path(out_path).write_text(text, encoding="utf-8")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.stderr.write("usage: scene_kdl_writer.py <in.scene.json> <out.dfscene>\n")
        sys.exit(2)
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    write_dfscene(data, sys.argv[2])
