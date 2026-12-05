"""Unit tests for tools/migrate_json_to_kdl.py."""

import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import migrate_json_to_kdl as mg  # noqa: E402


class MigrateJsonToKdlTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())

    def tearDown(self):
        shutil.rmtree(self.root)

    def test_migrates_full_project_tree(self):
        (self.root / "assets/scenes").mkdir(parents=True)
        (self.root / "assets/models").mkdir(parents=True)
        (self.root / "assets/materials").mkdir(parents=True)
        (self.root / "assets/data").mkdir(parents=True)

        (self.root / "project.json").write_text(
            json.dumps({"name": "Demo", "startScene": "assets/scenes/main.scene.json"}),
            encoding="utf-8",
        )
        (self.root / "dub.json").write_text('{"name": "demo"}', encoding="utf-8")
        (self.root / "assets/models/crate.gltf").write_text('{"asset":{"version":"2.0"}}', encoding="utf-8")
        (self.root / "assets/models/crate.gltf.meta").write_text(
            json.dumps({
                "guid": "0123",
                "importer": "gltf",
                "settings": {"animation": {"clip": "Walk*", "optimize": True}},
            }),
            encoding="utf-8",
        )
        (self.root / "assets/models/crate.asset.json").write_text(
            json.dumps({
                "format": "game-engine.asset",
                "version": 2,
                "kind": "model",
                "meta": {"name": "crate"},
                "render": {"source": "assets/models/crate.gltf", "primitive": None},
                "materials": [{"baseColor": [1, 1, 1], "baseMetalness": 0, "specularRoughness": 0.5}],
                "collision": {"triangleMesh": {"source": "render"}},
            }),
            encoding="utf-8",
        )
        (self.root / "assets/models/crate.asset.json.meta").write_text(
            json.dumps({"guid": "abcd", "importer": "model"}), encoding="utf-8"
        )
        (self.root / "assets/materials/mat.material.json").write_text(
            json.dumps({"baseColor": [1, 0, 0, 1], "roughness": 0.4}), encoding="utf-8"
        )
        (self.root / "assets/data/game.tune.json").write_text(
            json.dumps({"player": {"speed": 12, "dash": True}}), encoding="utf-8"
        )
        (self.root / "assets/scenes/road.splines.json").write_text(
            json.dumps({
                "format": "game-engine.splines",
                "version": 1,
                "splines": [{"name": "r0", "points": [[0, 0, 0], [10, 0, 0]]}],
            }),
            encoding="utf-8",
        )
        (self.root / "assets/scenes/main.scene.json").write_text(
            json.dumps({
                "format": "game-engine.scene",
                "version": 2,
                "meta": {"name": "Main", "units": "meters"},
                "strings": ["Crate", "assets/models/crate.asset.json"],
                "settings": {"gravity": [0, -9.81, 0], "iblPreset": "procedural_default"},
                "assetLinks": [{"guid": "abcd", "path": 1, "kind": "model"}],
                "entities": [{
                    "id": 1,
                    "name": 0,
                    "parent": 0,
                    "transform": {"pos": [1, 2, 3], "rot": [0, 0, 0, 1], "scale": [1, 1, 1]},
                    "visual": {"asset": 1, "kind": "mesh"},
                    "components": {"Health": {"hp": 100, "tags": ["hero"]}},
                }],
            }),
            encoding="utf-8",
        )

        n = mg.migrate_path(self.root)
        self.assertEqual(n, 8)

        # Untouched external JSON
        self.assertTrue((self.root / "dub.json").exists())
        self.assertTrue((self.root / "assets/models/crate.gltf").exists())

        # Migrated KDL files
        proj = (self.root / "project.kdl").read_text(encoding="utf-8")
        self.assertIn('startScene="assets/scenes/main.dfscene"', proj)
        self.assertFalse((self.root / "project.json").exists())

        scene = (self.root / "assets/scenes/main.dfscene").read_text(encoding="utf-8")
        self.assertIn('mesh "assets/models/crate.asset.kdl"', scene)
        self.assertIn('component "Health" hp=100', scene)

        self.assertTrue((self.root / "assets/models/crate.asset.kdl").exists())
        self.assertTrue((self.root / "assets/models/crate.asset.kdl.meta").exists())
        self.assertFalse((self.root / "assets/models/crate.asset.json.meta").exists())
        self.assertIn("animation clip=\"Walk*\"", (self.root / "assets/models/crate.gltf.meta").read_text(encoding="utf-8"))
        self.assertIn("player dash=true speed=12", (self.root / "assets/data/game.tune.kdl").read_text(encoding="utf-8"))
        self.assertIn('spline "r0"', (self.root / "assets/scenes/road.splines.kdl").read_text(encoding="utf-8"))
        self.assertIn("roughness=0.4", (self.root / "assets/materials/mat.material.kdl").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
