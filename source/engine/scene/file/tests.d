/// Golden & validation tests for `engine.scene.scene_file`.
module engine.scene.file.tests;

import std.algorithm : canFind;

import engine.scene.file.types;
import engine.scene.file.validate;
import engine.scene.scene_kdl : parseSceneKdl, parseSceneKdlWithSpans, sceneToKdl;

@safe:

/// Golden & validation suite (also invoked from `dub run --config=test-scene`).
void runSceneFileGoldenTests() {
    enum golden =
`scene "arena_01"

entity "Sun" pos=(0, 1, 0) {
    mesh "assets/models/crate.asset.json"
    physics static triangleMesh restitution=0.1
}

entity "Lamp" pos=(0, 5, 0) {
    light point color=(1, 0.9, 0.8) intensity=40 range=12 shadows=true
}
`;

    auto a = parseSceneKdl(golden);
    assert(a.meta.name == "arena_01");
    assert(a.meta.units == "meters");
    assert(a.strings.length == 3);
    assert(a.strings[1] == "assets/models/crate.asset.json");
    assert(a.settings.gravity[1] == -9.81f);
    assert(a.settings.iblPreset == "procedural_default");
    assert(a.entities.length == 2);

    assert(a.entities[0].id == 1);
    assert(a.entities[0].hasName && a.entities[0].name == 0);
    assert(a.entities[0].hasVisual && a.entities[0].visual.hasAsset);
    assert(a.entities[0].visual.asset == 1);
    assert(a.entities[0].hasPhysics);
    assert(a.entities[0].physics.shape == "triangleMesh");
    assert(a.entities[0].transform.rot == cast(float[4])[0f, 0f, 0f, 1f]);

    assert(a.entities[1].id == 2);
    assert(a.entities[1].hasLight);
    assert(a.entities[1].light.type == "point");
    assert(a.entities[1].light.castShadows);
    assert(a.entities[1].light.intensity == 40f);

    immutable written = sceneToKdl(a);
    assert(written == golden, "canonical KDL write must match golden exactly");
    assert(sceneToKdl(parseSceneKdl(written)) == golden);

    // Validation: mesh+dynamic
    {
        auto bad = a;
        bad.entities[0].physics.motion = "dynamic";
        auto v = validateScene(bad, false);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.meshDynamicForbidden));
    }

    // Validation: out-of-range PBR float with exact SourceSpan
    {
        auto res = parseSceneKdlWithSpans("scene \"x\"\nentity \"Box\" {\n    material specularRoughness=1.5\n}\n", "test.dfscene");
        assert(res.ok);
        auto v = validateScene(res.scene, false, &res.spans);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.outOfRange && i.span.line == 3));
    }

    // Validation: light UBO overflow
    {
        SceneFile over;
        over.meta.name = "x";
        over.settings = SceneSettingsData.init;
        foreach (i; 0 .. SCENE_MAX_POINT_LIGHTS + 1) {
            SceneEntityData e;
            e.id = cast(uint)(i + 1);
            e.hasLight = true;
            e.light.type = "point";
            over.entities ~= e;
        }
        auto v = validateScene(over, false);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.tooManyPointLights));
    }

    // Shadow budget -> warning + clamp
    {
        SceneFile sh;
        sh.meta.name = "x";
        foreach (i; 0 .. SCENE_MAX_POINT_SHADOW_CASTERS + 2) {
            SceneEntityData e;
            e.id = cast(uint)(i + 1);
            e.hasLight = true;
            e.light.type = "point";
            e.light.castShadows = true;
            sh.entities ~= e;
        }
        auto v = validateScene(sh, false);
        assert(v.ok);
        assert(v.warnings.canFind!(i => i.code == SceneValidationCode.shadowBudgetExceeded));
        immutable n = clampShadowBudget(sh);
        assert(n == 2);
        uint still;
        foreach (ref e; sh.entities)
            if (e.hasLight && e.light.castShadows)
                still++;
        assert(still == SCENE_MAX_POINT_SHADOW_CASTERS);
    }

    // Missing asset
    {
        SceneFile miss;
        miss.meta.name = "x";
        miss.strings = ["no/such/asset.asset.json"];
        SceneEntityData e;
        e.id = 1;
        e.hasVisual = true;
        e.visual.hasAsset = true;
        e.visual.asset = 0;
        miss.entities ~= e;
        auto v = validateScene(miss, true);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.missingAsset));
    }

    // OpenPBR material round-trip
    {
        SceneFile opbr;
        opbr.meta.name = "opbr_test";
        SceneEntityData e;
        e.id = 1;
        e.hasMaterial = true;
        e.material.baseColor = [0.2f, 0.4f, 0.8f];
        e.material.baseMetalness = 0.75f;
        e.material.specularRoughness = 0.25f;
        e.material.specularIor = 1.7f;
        e.material.coatWeight = 0.9f;
        e.material.coatRoughness = 0.05f;
        e.material.fuzzWeight = 0.6f;
        e.material.thinFilmWeight = 0.5f;
        e.material.thinFilmThicknessMin = 150.0f;
        e.material.anisotropyRotation = 0.25f;
        e.material.transmissionWeight = 0.85f;
        e.material.transmissionColor = [0.3f, 0.9f, 0.75f];
        e.material.transmissionDepth = 2.0f;
        e.material.transmissionDispersion = 0.5f;
        e.material.transmissionThickness = 0.8f;
        opbr.entities ~= e;
        immutable kdl = sceneToKdl(opbr);
        auto parsed = parseSceneKdl(kdl);
        assert(parsed.entities.length == 1 && parsed.entities[0].hasMaterial);
        assert(parsed.entities[0].material.specularIor == 1.7f);
        assert(parsed.entities[0].material.coatWeight == 0.9f);
        assert(parsed.entities[0].material.fuzzWeight == 0.6f);
        assert(parsed.entities[0].material.thinFilmWeight == 0.5f);
        assert(parsed.entities[0].material.thinFilmThicknessMin == 150.0f);
        assert(parsed.entities[0].material.anisotropyRotation == 0.25f);
        assert(parsed.entities[0].material.transmissionWeight == 0.85f);
        assert(parsed.entities[0].material.transmissionColor[1] == 0.9f);
        assert(parsed.entities[0].material.transmissionDepth == 2.0f);
        assert(parsed.entities[0].material.transmissionDispersion == 0.5f);
        assert(parsed.entities[0].material.transmissionThickness == 0.8f);
        assert(sceneToKdl(parsed) == kdl);
    }
}

@safe unittest {
    runSceneFileGoldenTests();
}

@("sceneFile.fogRoundTrip") unittest {
    SceneFile s;
    s.meta = SceneMeta("f", "meters");
    s.settings.hasFog = true;
    s.settings.fog.color = [0.5f, 0.6f, 0.7f];
    s.settings.fog.density = 0.004f;
    s.settings.fog.heightBase = 10;
    s.settings.fog.heightFalloff = 0.03f;
    s.settings.fog.startDistance = 20;
    s.settings.fog.maxOpacity = 0.9f;

    immutable kdl = sceneToKdl(s);
    auto a = parseSceneKdl(kdl);
    assert(a.settings.hasFog && a.settings.fog.enabled);
    assert(a.settings.fog.density == 0.004f && a.settings.fog.heightBase == 10);
    assert(sceneToKdl(a) == kdl);
}

@("sceneFile.v2ManifestAndPerChunkLights") unittest {
    SceneFile v2;
    v2.schemaVersion = sceneSchemaVersionV2;
    v2.meta = SceneMeta("open_world", "meters");
    v2.strings = ["assets/models/rock.asset.json"];
    v2.hasCellBounds = true;
    v2.cellBounds = SceneCellBounds([-1536, -64, -1536], [1536, 512, 1536]);
    v2.assetLinks ~= SceneAssetLink("0123456789abcdef0123456789abcdef", 0, "model");
    v2.hasChunkManifest = true;
    v2.chunkManifest.cellSize = 256.0f;
    v2.chunkManifest.loadRadius = 512.0f;
    v2.chunkManifest.unloadRadius = 640.0f;
    v2.chunkManifest.chunks ~= SceneChunkDescriptor(
        0, 0, SceneCellBounds([0, -10, 0], [256, 200, 256]),
        "assets/scenes/chunk_0_0.dfscene", "assets/nav/chunk_0_0.navmesh");

    SceneEntityData rock;
    rock.id = 1;
    rock.hasVisual = true;
    rock.visual.hasAsset = true;
    rock.visual.asset = 0;
    rock.visual.hasAssetGuid = true;
    rock.visual.assetGuid = "0123456789abcdef0123456789abcdef";
    v2.entities ~= rock;

    foreach (i; 0 .. 40) {
        SceneEntityData l;
        l.id = cast(uint)(i + 2);
        l.transform.pos = [i < 20 ? 10.0f : 300.0f, 3.0f, 10.0f];
        l.hasLight = true;
        l.light.type = "point";
        v2.entities ~= l;
    }
    auto valOk = validateScene(v2, false);
    assert(valOk.ok, "20 point lights per chunk cell must pass v2 validation");

    SceneFile overChunk = v2;
    foreach (i; 0 .. SCENE_MAX_POINT_LIGHTS - 20 + 1) {
        SceneEntityData l;
        l.id = cast(uint)(100 + i);
        l.transform.pos = [10.0f, 3.0f, 10.0f];
        l.hasLight = true;
        l.light.type = "point";
        overChunk.entities ~= l;
    }
    auto valBad = validateScene(overChunk, false);
    assert(!valBad.ok);
    assert(valBad.errors.canFind!(x => x.code == SceneValidationCode.tooManyPointLights));

    immutable kdl = sceneToKdl(v2);
    auto parsed = parseSceneKdl(kdl);
    assert(parsed.schemaVersion == 2);
    assert(parsed.hasCellBounds);
    assert(parsed.assetLinks.length == 1 && parsed.assetLinks[0].guid == "0123456789abcdef0123456789abcdef");
    assert(parsed.hasChunkManifest && parsed.chunkManifest.chunks.length == 1);
    assert(parsed.chunkManifest.chunks[0].navmeshPath == "assets/nav/chunk_0_0.navmesh");
    assert(parsed.entities[0].visual.hasAssetGuid);
    assert(sceneToKdl(parsed) == kdl);
}

@("scene: parent cycles are rejected")
unittest {
    static SceneFile make(uint[] parents) {
        SceneFile s;
        foreach (i, p; parents) {
            SceneEntityData e;
            e.id = cast(uint) i + 1;
            e.parent = p;
            s.entities ~= e;
        }
        return s;
    }
    auto ok = make([0, 1, 2, 1]);
    assert(validateScene(ok, false).ok);
    auto self = make([1]);
    auto loop = make([0, 4, 2, 3]);
    foreach (bad; [self, loop]) {
        auto v = validateScene(bad, false);
        assert(v.errors.length == 1 && v.errors[0].code == SceneValidationCode.parentCycle);
    }
}
