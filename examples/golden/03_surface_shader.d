/// Golden Example 03: Custom WGSL surface shader (`surface` + `displace`) with `surfaceParams`.
module golden_03_surface_shader;

import engine.app : App;
import engine.graphics.material : Material, MaterialParams;
import engine.graphics.texmesh : TexMesh;
import engine.graphics.texture : Sampler, Texture, TextureFilter, TextureWrap;
import engine.graphics.types : Color4;
import engine.math.vec : Vec3;
import engine.scene.camera : Camera;
import engine.scene.scene3d_textured : Scene3DTextured;

@safe:

private enum string kPulseWgsl = q{
fn displace(localPos: vec3<f32>, localNormal: vec3<f32>) -> vec3<f32> {
    let amp = surfaceParams.p0.x;
    return localPos + localNormal * (sin(frame.time * 4.0 + localPos.y * 3.0) * amp);
}
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut {
    var out = base;
    out.emission = surfaceParams.p1.rgb * (0.5 + 0.5 * sin(frame.time * 4.0));
    return out;
}
};

void main(string[] args) {
    bool headless = false;
    foreach (a; args) if (a == "--headless-check") headless = true;

    auto app = headless
        ? App.createHeadless(256, 256)
        : App.create("Golden 03: Surface Shader", 960, 540);
    scope (exit) app.destroy();

    auto scene = Scene3DTextured.create(app.gpu, 16, createIbl: false);
    scope (exit) scene.destroy();
    immutable shaderId = scene.createSurfaceShader(kPulseWgsl);
    assert(shaderId != 0, "custom surface shader must compile");

    auto mesh = TexMesh.sphere(app.gpu, 24, 16);
    auto tex = Texture.solid(app.gpu, 255, 255, 255);
    auto smp = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope (exit) { mesh.destroy(); tex.destroy(); smp.destroy(); }

    MaterialParams mp;
    mp.baseColor = [0.15f, 0.45f, 0.85f];
    mp.specularRoughness = 0.25f;
    auto mat = Material.create(app.gpu, scene.materialLayout(), smp, tex, mp, null, null, null, null);
    scope (exit) mat.destroy();
    mat.surfaceShader = shaderId;
    float[16] params = 0.0f;
    params[0] = 0.08f; // p0.x: displacement amplitude
    params[4] = 0.2f; params[5] = 0.7f; params[6] = 1.0f; // p1.rgb: pulse glow
    mat.updateSurfaceParams(app.gpu, params);

    auto cam = Camera.create(0.9f, headless ? 256 : 960, headless ? 256 : 540, 0.1f, 50.0f);
    cam.lookAt(Vec3(0, 0.5f, 3.0f), Vec3(0, 0, 0));

    uint frames = 0;
    while (app.running()) {
        app.pollEvents();
        auto f = app.beginFrame(Color4(0.05f, 0.06f, 0.09f, 1));
        if (!f.valid) break;
        scene.setTime(frames * (1.0f / 60.0f));
        scene.begin(cam);
        scene.draw(mesh, mat, Vec3(0, 0, 0), Vec3(1, 1, 1));
        scene.end(f);
        app.resolvePost(f);
        if (headless && frames == 1) app.requestCapture();
        app.endFrame(f);
        frames++;
        if (headless && frames >= 2) {
            uint w, h;
            auto px = app.readCapture(w, h);
            assert(w == 256 && h == 256 && px.length == 256 * 256 * 4);
            break;
        }
    }
}
