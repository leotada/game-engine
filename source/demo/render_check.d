/// GPU regression checks for the renderer. Each check draws a small scene,
/// reads the presented frame back and asserts on the pixels.
///
///   dub run --config=render-check                  # every check
///   dub run --config=render-check -- --check=unlit # one check
///   dub run --config=render-check -- --dump=DIR    # also write the frames as PNG
///   dub run --config=render-check -- --bench --size=1920x1080  # profiler zones of each feature
///
/// Exit code 0 = every selected check passed.
module demo.render_check;

import std.stdio : writefln, writeln;

import engine.app : App;
import demo.render_checks.culling;
import demo.render_checks.decals_core;
import demo.render_checks.harness;
import demo.render_checks.particles_sky;
import demo.render_checks.pbr;
import demo.render_checks.post_aa;
import demo.render_checks.post_effects;
import demo.render_checks.shadows;
import demo.render_checks.surfaces;
import demo.render_checks.textures;
import demo.render_checks.warmup;

@safe:

private struct Check {
    string name;
    bool function(ref App) @safe run;
}

private immutable Check[] checks = [
    Check("unlit", &checkUnlit),
    Check("srgb", &checkSrgb),
    Check("aa", &checkAa),
    Check("mask", &checkMask),
    Check("gpucull", &checkGpuCull),
    Check("passinputs", &checkPassInputs),
    Check("ao", &checkAo),
    Check("specaa", &checkSpecularAa),
    Check("vcolor", &checkVertexColor),
    Check("volumetric", &checkVolumetric),
    Check("exposure", &checkExposure),
    Check("particles", &checkParticles),
    Check("bc", &checkBc),
    Check("thin", &checkThin),
    Check("stars", &checkStars),
    Check("antitile", &checkAntiTiling),
    Check("shadowbatch", &checkShadowBatch),
    Check("backfaces", &checkClosedBackFaces),
    Check("derive", &checkDeriveMesh),
    Check("thinwall", &checkThinWall),
    Check("objectlod", &checkObjectLod),
    Check("decals", &checkDecals),
    Check("pipelinewarmup", &checkPipelineWarmup),
];

int main(string[] args) {
    import std.algorithm.searching : startsWith;
    string only;
    bool headless = false;
    foreach (a; args[1 .. $]) {
        if (a.startsWith("--check=")) only = a["--check=".length .. $];
        else if (a == "--headless") headless = true;
        else if (a == "--bench") bench = true;
        else if (a.startsWith("--size=")) {
            import std.conv : to;
            import std.string : split;
            auto wh = a["--size=".length .. $].split("x");
            if (wh.length == 2) { WIN_W = wh[0].to!uint; WIN_H = wh[1].to!uint; }
        }
        else if (a.startsWith("--dump=")) dumpDir = a["--dump=".length .. $];
    }
    auto app = headless
        ? App.createHeadless(WIN_W, WIN_H)
        : App.create("Render check", WIN_W, WIN_H);
    if (!headless) app.setVsync(false);
    uint failed = 0, ran = 0;
    foreach (ref c; checks) {
        if (only.length && c.name != only) continue;
        writeln("[", c.name, "]");
        ran++;
        if (!c.run(app)) failed++;
    }
    app.destroy();
    writefln("RENDER_CHECK %s (%s run, %s failed)", ran > 0 && failed == 0 ? "PASS" : "FAIL", ran, failed);
    return ran > 0 && failed == 0 ? 0 : 1;
}
