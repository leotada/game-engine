"""Unit tests for the pure backend of tools/blender_export_scene.py (no Blender).

Run: python3 -m unittest tools/test_blender_export_scene.py
"""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import blender_export_scene as bx  # noqa: E402


class ExportWorldTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.root, "assets/w/t/meshes"))
        with open(os.path.join(self.root, "assets/w/t/meshes/rock.glb"), "wb") as f:
            f.write(b"glTF")

    def tearDown(self):
        shutil.rmtree(self.root)

    def read_text(self, rel):
        with open(os.path.join(self.root, rel), encoding="utf-8") as f:
            return f.read()

    def desc(self, **extra):
        d = {
            "name": "t",
            "meshes": {"rock": {"glb": "assets/w/t/meshes/rock.glb", "halfExtents": [1, 1, 1],
                                "hullPoints": [[-1, -1, -1], [1, 1, 1], [1, -1, 1]]}},
            "objects": [
                {"name": "sun", "position": [0, 50, 0], "light": {"type": "directional", "intensity": 3}},
                {"name": "a", "position": [10, 0, 10], "mesh": "rock", "surface": "ice"},
                {"name": "b", "position": [300, 2, 20], "mesh": "rock", "physics": "dynamic",
                 "shape": "triangleMesh", "mass": 5},
                {"name": "c", "position": [-5, 0, 600], "mesh": "rock", "global": True},
            ],
            "splines": [{"name": "road", "kind": "catmullRom", "width": 7,
                         "points": [[0, 0, 0], [100, 0, 0], [200, 0, 50]]}],
        }
        d.update(extra)
        return d

    def test_chunks_root_and_splines(self):
        r = bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None)
        self.assertEqual([c["coord"] for c in r["chunks"]], [[0, 0], [1, 0]])
        root = self.read_text("assets/w/t.dfscene")
        self.assertIn('scene "t"', root)
        self.assertIn("loadRadius=384", root)
        self.assertIn('assetLink ', root)
        chunk = self.read_text("assets/w/t/chunks/chunk_1_0.dfscene")
        self.assertIn("convexHull", chunk)
        self.assertIn("mass=5", chunk)
        self.assertIn("cellBounds min=(256,", chunk)
        self.assertEqual(len(r["warnings"]), 1)
        c0 = self.read_text("assets/w/t/chunks/chunk_0_0.dfscene")
        self.assertIn("friction=", c0)
        splines = self.read_text("assets/w/t/t.splines.kdl")
        self.assertIn("width=7", splines)
        asset = self.read_text("assets/w/t/meshes/rock.asset.kdl")
        self.assertIn('render source="assets/w/t/meshes/rock.glb"', asset)
        self.assertIn("convexHull maxVertexCount=64", asset)
        self.assertTrue(os.path.exists(os.path.join(self.root, "assets/w/t/export_report.kdl")))

    def test_guids_are_stable_across_reexports(self):
        import re
        bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None)
        m1 = self.read_text("assets/w/t/meshes/rock.asset.kdl.meta")
        g1 = re.search(r'guid="([^"]+)"', m1).group(1)
        bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None)
        m2 = self.read_text("assets/w/t/meshes/rock.asset.kdl.meta")
        self.assertEqual(re.search(r'guid="([^"]+)"', m2).group(1), g1)
        self.assertEqual(g1, bx.guid_for("assets/w/t/meshes/rock.asset.kdl"))

    def test_rejects_bad_input(self):
        with self.assertRaises(ValueError):
            bx.export_world(self.desc(objects=[{"name": "x", "position": [0, 0, 0], "mesh": "rock",
                                                 "surface": "lava"}]), self.root, "assets/w", 256,
                            log=lambda m: None)
        with self.assertRaises(ValueError):
            bx.export_world(self.desc(), self.root, "assets/w", 256, load_radius=500, unload_radius=100,
                            log=lambda m: None)
        bad = self.desc(splines=[{"name": "b", "kind": "bezier", "points": [[0, 0, 0], [1, 0, 0]]}])
        r = bx.export_world(bad, self.root, "assets/w", 256, log=lambda m: None)
        self.assertEqual(r["splines"], 0)

    def test_axis_conversion(self):
        self.assertEqual(bx.blender_to_engine_vec((1, 2, 3)), [1, 3, -2])
        self.assertEqual(bx.blender_to_engine_scale((1, 2, 3)), [1, 3, 2])
        # 90° about Blender Z (up) is 90° about engine Y.
        import math
        s = math.sin(math.pi / 4)
        q = bx.blender_to_engine_quat((s, 0, 0, s))
        self.assertAlmostEqual(q[1], s)
        self.assertAlmostEqual(q[3], s)
        self.assertEqual(bx.cell_of([-1, 0, 257], 256), (-1, 1))


REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REAL_GESC = os.path.join(REPO, "dawnforge-gesc")


class GescFormatTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.root, "assets/w/t/meshes"))
        with open(os.path.join(self.root, "assets/w/t/meshes/rock.glb"), "wb") as f:
            f.write(b"glTF")
        self._env = os.environ.pop("GAME_ENGINE_GESC", None)

    def tearDown(self):
        shutil.rmtree(self.root)
        if self._env is not None:
            os.environ["GAME_ENGINE_GESC"] = self._env

    desc = ExportWorldTests.desc
    read_text = ExportWorldTests.read_text

    def fake_tool(self):
        """A stand-in tool: `encode` copies, `verify` succeeds. Records invocations."""
        path = os.path.join(self.root, "fake-gesc")
        with open(path, "w") as f:
            f.write("#!/bin/sh\necho \"$@\" >> \"$0.log\"\n"
                    "[ \"$1\" = encode ] && cp \"$2\" \"$3\"\nexit 0\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        return path

    def test_missing_tool_is_a_clear_error(self):
        from unittest import mock
        fake_module = os.path.join(self.root, "tools", "blender_export_scene.py")
        with mock.patch.object(bx, "__file__", fake_module), mock.patch.dict(os.environ, {"PATH": ""}):
            with self.assertRaises(FileNotFoundError) as cm:
                bx.find_gesc_tool(None, self.root)
        self.assertIn("dub build --config=gesc", str(cm.exception))
        with self.assertRaises(FileNotFoundError):
            bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None,
                            fmt="gesc", gesc_tool=os.path.join(self.root, "nope"))

    def test_unknown_format_rejected(self):
        with self.assertRaises(ValueError):
            bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None, fmt="bin")

    def test_gesc_format_with_fake_tool(self):
        tool = self.fake_tool()
        r = bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None,
                            fmt="gesc", gesc_tool=tool, gesc_level=3)
        base = "assets/w/t/chunks/chunk_%d_0"
        self.assertEqual([c["scenePath"] for c in r["chunks"]], [(base % 0) + ".gesc", (base % 1) + ".gesc"])
        self.assertEqual(r["chunks"][0]["sourcePath"], (base % 0) + ".dfscene")
        for i in (0, 1):  # editable KDL sources are still written
            self.assertTrue(os.path.exists(os.path.join(self.root, (base % i) + ".dfscene")))
            self.assertTrue(os.path.exists(os.path.join(self.root, (base % i) + ".gesc")))
        root = self.read_text("assets/w/t.dfscene")
        self.assertIn((base % 0) + ".gesc", root)
        self.assertIn((base % 1) + ".gesc", root)
        with open(tool + ".log") as f:
            log = f.read()
        self.assertIn("--level=3", log)
        self.assertIn("verify", log)

    def test_default_format_is_dfscene(self):
        r = bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None)
        self.assertTrue(all(c["scenePath"].endswith(".dfscene") for c in r["chunks"]))

    def test_dfscene_format_outputs_kdl(self):
        r = bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None, fmt="dfscene")
        self.assertTrue(r["rootScene"].endswith(".dfscene"))
        self.assertTrue(all(c["scenePath"].endswith(".dfscene") for c in r["chunks"]))
        with open(os.path.join(self.root, r["rootScene"]), encoding="utf-8") as f:
            root_kdl = f.read()
        self.assertIn('scene "t"', root_kdl)
        self.assertIn("chunks ", root_kdl)
        df_bin = os.path.join(REPO, "df")
        if os.path.isfile(df_bin):
            subprocess.run([df_bin, "scene", "validate", "--no-assets",
                            os.path.join(self.root, r["rootScene"])], check=True, capture_output=True)
            for c in r["chunks"]:
                subprocess.run([df_bin, "scene", "validate", "--no-assets",
                                os.path.join(self.root, c["scenePath"])], check=True, capture_output=True)

    @unittest.skipUnless(os.path.isfile(REAL_GESC), "dawnforge-gesc not built (dub build --config=gesc)")
    def test_gesc_round_trip_with_real_tool(self):
        r = bx.export_world(self.desc(), self.root, "assets/w", 256, log=lambda m: None,
                            fmt="gesc", gesc_tool=REAL_GESC)
        for c in r["chunks"]:
            out = os.path.join(self.root, "decoded.dfscene")
            subprocess.run([REAL_GESC, "decode", os.path.join(self.root, c["scenePath"]), out], check=True,
                           capture_output=True)
            with open(out, encoding="utf-8") as f:
                dec = f.read()
            self.assertIn("entity ", dec)
            self.assertIn("cellBounds ", dec)


if __name__ == "__main__":
    unittest.main()
