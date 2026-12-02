// Offline-pipeline oracle for the D port (plan-ozz-animation-port.md §15).
//
// Builds deterministic synthetic Raw* inputs, runs them through upstream's offline builders,
// optimizers and extractors (ozz-animation 744eb9d), and writes for each case:
//   <case>.raw  the inputs, in the simple dump format below (read by engine.animation.testing)
//   <case>.ozz  the expected runtime archive(s), back to back
//
// Dump format (little-endian): a sequence of sections `u32 kind` + payload.
//   1 skeleton   : u32 rootCount, then joints recursively:
//                  u32 nameLen, name bytes, f32[10] (t.xyz r.xyzw s.xyz), u32 childCount, children
//   2 animation  : f32 duration, u32 nameLen, name, u32 trackCount, per track:
//                  u32 n, n x (time, x, y, z); u32 n, n x (time, x, y, z, w); u32 n, n x (time, x, y, z)
//   3..7 track   : float, float2, float3, float4, quaternion track:
//                  u32 nameLen, name, u32 n, n x (u8 interpolation, f32 ratio, f32[dim] value)
//   100 params   : u32 n, f32[n] (meaning documented per case in offline_tests.d)
//
// Usage: offline_gen <out-dir> [<raw-skeleton.ozz> <raw-animation.ozz> <name>]...
// Extra triplets are raw archives written by gltf2ozz ("raw": true); they become optimizer cases.

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "ozz/animation/offline/additive_animation_builder.h"
#include "ozz/animation/offline/animation_builder.h"
#include "ozz/animation/offline/animation_optimizer.h"
#include "ozz/animation/offline/motion_extractor.h"
#include "ozz/animation/offline/raw_animation.h"
#include "ozz/animation/offline/raw_skeleton.h"
#include "ozz/animation/offline/raw_track.h"
#include "ozz/animation/offline/skeleton_builder.h"
#include "ozz/animation/offline/track_builder.h"
#include "ozz/animation/offline/track_optimizer.h"
#include "ozz/animation/runtime/animation.h"
#include "ozz/animation/runtime/skeleton.h"
#include "ozz/animation/runtime/track.h"
#include "ozz/base/io/archive.h"
#include "ozz/base/io/stream.h"
#include "ozz/base/maths/simd_math.h"
#include "ozz/base/maths/soa_transform.h"
#include "ozz/base/memory/unique_ptr.h"

using namespace ozz;
using namespace ozz::animation;
using namespace ozz::animation::offline;

static std::string g_out;

// ---------------------------------------------------------------------------------------------
// Deterministic generator (inputs are dumped, so D never needs to mirror it).

static uint32_t g_seed = 0x2545F491u;
static uint32_t Next() {
  g_seed = g_seed * 1664525u + 1013904223u;
  return g_seed;
}
static float Rand(float a, float b) {
  return a + (b - a) * (static_cast<float>(Next() >> 8) / 16777216.f);
}
static math::Float3 RandF3(float a, float b) {
  return math::Float3(Rand(a, b), Rand(a, b), Rand(a, b));
}
static math::Quaternion RandQuat() {
  float x = Rand(-1, 1), y = Rand(-1, 1), z = Rand(-1, 1), w = Rand(-1, 1);
  const float l = std::sqrt(x * x + y * y + z * z + w * w);
  if (l < 1e-3f) return math::Quaternion::identity();
  return math::Quaternion(x / l, y / l, z / l, w / l);
}
static math::Transform RandTransform() {
  math::Transform t;
  t.translation = RandF3(-1, 1);
  t.rotation = RandQuat();
  t.scale = math::Float3(Rand(.5f, 1.5f), Rand(.5f, 1.5f), Rand(.5f, 1.5f));
  return t;
}
// Sorted, strictly increasing times in [0, duration], optionally pinned to the ends.
static std::vector<float> RandTimes(int n, float duration, bool pinEnds) {
  std::vector<float> t;
  if (n <= 0) return t;
  const float step = duration / n;
  for (int i = 0; i < n; ++i) t.push_back(step * i + Rand(0.f, step * .9f));
  if (pinEnds) {
    t.front() = 0.f;
    if (n > 1) t.back() = duration;
  }
  return t;
}

// ---------------------------------------------------------------------------------------------
// Dump writer.

struct Dump {
  std::vector<uint8_t> b;
  void U8(uint8_t v) { b.push_back(v); }
  void U32(uint32_t v) {
    for (int i = 0; i < 4; ++i) b.push_back(static_cast<uint8_t>(v >> (8 * i)));
  }
  void F32(float f) {
    uint32_t v;
    std::memcpy(&v, &f, 4);
    U32(v);
  }
  void Str(const std::string& s) {
    U32(static_cast<uint32_t>(s.size()));
    b.insert(b.end(), s.begin(), s.end());
  }
  void F3(const math::Float3& v) { F32(v.x); F32(v.y); F32(v.z); }
  void Q(const math::Quaternion& q) { F32(q.x); F32(q.y); F32(q.z); F32(q.w); }

  void Joint(const RawSkeleton::Joint& j) {
    Str(std::string(j.name.c_str()));
    F3(j.transform.translation);
    Q(j.transform.rotation);
    F3(j.transform.scale);
    U32(static_cast<uint32_t>(j.children.size()));
    for (auto& c : j.children) Joint(c);
  }
  void Skeleton(const RawSkeleton& s) {
    U32(1);
    U32(static_cast<uint32_t>(s.roots.size()));
    for (auto& r : s.roots) Joint(r);
  }
  void Animation(const RawAnimation& a) {
    U32(2);
    F32(a.duration);
    Str(std::string(a.name.c_str()));
    U32(static_cast<uint32_t>(a.tracks.size()));
    for (auto& t : a.tracks) {
      U32(static_cast<uint32_t>(t.translations.size()));
      for (auto& k : t.translations) { F32(k.time); F3(k.value); }
      U32(static_cast<uint32_t>(t.rotations.size()));
      for (auto& k : t.rotations) { F32(k.time); Q(k.value); }
      U32(static_cast<uint32_t>(t.scales.size()));
      for (auto& k : t.scales) { F32(k.time); F3(k.value); }
    }
  }
  void Value(float v) { F32(v); }
  void Value(const math::Float2& v) { F32(v.x); F32(v.y); }
  void Value(const math::Float3& v) { F3(v); }
  void Value(const math::Float4& v) { F32(v.x); F32(v.y); F32(v.z); F32(v.w); }
  void Value(const math::Quaternion& v) { Q(v); }
  template <typename _Track>
  void Track(uint32_t kind, const _Track& t) {
    U32(kind);
    Str(std::string(t.name.c_str()));
    U32(static_cast<uint32_t>(t.keyframes.size()));
    for (auto& k : t.keyframes) {
      U8(static_cast<uint8_t>(k.interpolation));
      F32(k.ratio);
      Value(k.value);
    }
  }
  void Params(const std::vector<float>& p) {
    U32(100);
    U32(static_cast<uint32_t>(p.size()));
    for (float f : p) F32(f);
  }
  void Save(const std::string& name) const {
    FILE* f = std::fopen((g_out + "/" + name + ".raw").c_str(), "wb");
    if (!f) { std::fprintf(stderr, "cannot write %s\n", name.c_str()); std::exit(1); }
    std::fwrite(b.data(), 1, b.size(), f);
    std::fclose(f);
  }
};

// Output archive for one case; objects are appended in call order.
struct Out {
  io::File file;
  io::OArchive ar;
  explicit Out(const std::string& name)
      : file((g_out + "/" + name + ".ozz").c_str(), "wb"), ar(&file) {}
};

static void Fail(const char* what, const std::string& name) {
  std::fprintf(stderr, "%s failed for case %s\n", what, name.c_str());
  std::exit(1);
}

// ---------------------------------------------------------------------------------------------
// Skeletons.

static RawSkeleton::Joint MakeJoint(const std::string& name) {
  RawSkeleton::Joint j;
  j.name = name.c_str();
  j.transform = RandTransform();
  return j;
}

static RawSkeleton SkeletonFive() {  // 7 joints, not a multiple of 4
  RawSkeleton s;
  s.roots.push_back(MakeJoint("root"));
  for (int i = 0; i < 4; ++i) s.roots[0].children.push_back(MakeJoint("c" + std::to_string(i)));
  s.roots[0].children[1].children.push_back(MakeJoint("c1_a"));
  s.roots[0].children[3].children.push_back(MakeJoint("c3_a"));
  return s;
}

static RawSkeleton SkeletonChain(int n) {
  RawSkeleton s;
  s.roots.push_back(MakeJoint("j0"));
  RawSkeleton::Joint* cur = &s.roots[0];
  for (int i = 1; i < n; ++i) {
    cur->children.push_back(MakeJoint("j" + std::to_string(i)));
    cur = &cur->children[0];
  }
  return s;
}

static void SkeletonCase(const std::string& name, const RawSkeleton& raw) {
  Dump d;
  d.Skeleton(raw);
  d.Save(name);
  unique_ptr<Skeleton> skel = SkeletonBuilder()(raw);
  if (!skel) Fail("SkeletonBuilder", name);
  Out o(name);
  o.ar << *skel;
}

static void Skeletons() {
  {
    RawSkeleton s;
    s.roots.push_back(MakeJoint("only"));
    SkeletonCase("sk_single", s);
  }
  SkeletonCase("sk_five", SkeletonFive());
  {
    RawSkeleton s;
    for (int r = 0; r < 3; ++r) {
      s.roots.push_back(MakeJoint("r" + std::to_string(r)));
      for (int c = 0; c < r + 1; ++c) {
        s.roots[r].children.push_back(MakeJoint("r" + std::to_string(r) + "_" + std::to_string(c)));
        s.roots[r].children[c].children.push_back(
            MakeJoint("r" + std::to_string(r) + "_" + std::to_string(c) + "_x"));
      }
    }
    SkeletonCase("sk_multiroot", s);
  }
  SkeletonCase("sk_chain40", SkeletonChain(40));
  {
    RawSkeleton s;
    s.roots.push_back(MakeJoint("hub"));
    for (int i = 0; i < 70; ++i) {
      s.roots[0].children.push_back(MakeJoint("spoke" + std::to_string(i)));
      if (i % 9 == 0) s.roots[0].children[i].children.push_back(MakeJoint("tip" + std::to_string(i)));
    }
    SkeletonCase("sk_wide", s);
  }
}

// ---------------------------------------------------------------------------------------------
// Animations (AnimationBuilder).

static RawAnimation RandAnimation(const std::string& name, int tracks, float duration, int minKeys,
                                  int maxKeys, bool pinEnds) {
  RawAnimation a;
  a.name = name.c_str();
  a.duration = duration;
  a.tracks.resize(tracks);
  for (auto& t : a.tracks) {
    const int nt = minKeys + static_cast<int>(Next() % (maxKeys - minKeys + 1));
    const int nr = minKeys + static_cast<int>(Next() % (maxKeys - minKeys + 1));
    const int ns = minKeys + static_cast<int>(Next() % (maxKeys - minKeys + 1));
    for (float time : RandTimes(nt, duration, pinEnds)) t.translations.push_back({time, RandF3(-2, 2)});
    for (float time : RandTimes(nr, duration, pinEnds)) t.rotations.push_back({time, RandQuat()});
    for (float time : RandTimes(ns, duration, pinEnds))
      t.scales.push_back({time, math::Float3(Rand(.5f, 2), Rand(.5f, 2), Rand(.5f, 2))});
  }
  return a;
}

static void AnimationCase(const std::string& name, const RawAnimation& raw, float iframe) {
  if (!raw.Validate()) Fail("RawAnimation::Validate", name);
  Dump d;
  d.Animation(raw);
  d.Params({iframe});
  d.Save(name);
  AnimationBuilder builder;
  builder.iframe_interval = iframe;
  unique_ptr<Animation> anim = builder(raw);
  if (!anim) Fail("AnimationBuilder", name);
  Out o(name);
  o.ar << *anim;
}

static void Animations() {
  AnimationCase("an_basic", RandAnimation("basic", 5, 2.f, 0, 6, false), 0.f);
  AnimationCase("an_pinned", RandAnimation("pinned", 6, 1.5f, 2, 5, true), 0.f);
  {
    RawAnimation a;
    a.name = "empty";
    a.duration = 1.f;
    a.tracks.resize(3);
    AnimationCase("an_empty", a, 0.f);
  }
  {
    RawAnimation a;
    a.name = "";
    a.duration = 0.75f;
    a.tracks.resize(2);
    for (auto& t : a.tracks) {
      t.translations.push_back({.3f, RandF3(-1, 1)});
      t.rotations.push_back({.3f, RandQuat()});
      t.scales.push_back({.3f, math::Float3(2, 2, 2)});
    }
    AnimationCase("an_single", a, 0.f);
  }
  AnimationCase("an_many", RandAnimation("many", 2, 10.f, 300, 300, false), 0.f);
  AnimationCase("an_iframe", RandAnimation("iframe", 9, 3.f, 30, 40, false), .25f);
  AnimationCase("an_iframe_long", RandAnimation("iframe_long", 13, 4.f, 60, 90, true), .5f);
  AnimationCase("an_iframe_big", RandAnimation("iframe_big", 3, 1.f, 5, 8, false), 10.f);
}

// ---------------------------------------------------------------------------------------------
// Smooth animations for the optimizer, additive builder and motion extractor.

static RawAnimation SmoothAnimation(const std::string& name, int tracks, float duration, float hz,
                                    float amplitude, float noise) {
  RawAnimation a;
  a.name = name.c_str();
  a.duration = duration;
  a.tracks.resize(tracks);
  const int n = static_cast<int>(duration * hz) + 1;
  for (int j = 0; j < tracks; ++j) {
    auto& t = a.tracks[j];
    const float ph = Rand(0, 6.28f), fr = Rand(.5f, 2.f);
    for (int k = 0; k < n; ++k) {
      const float time = std::fmin(duration, k / hz);
      const float s = std::sin(ph + fr * time * 6.2831853f);
      const float c = std::cos(ph + fr * time * 3.f);
      t.translations.push_back(
          {time, math::Float3(amplitude * s + Rand(-noise, noise), .1f * j + Rand(-noise, noise),
                              amplitude * c * .5f + Rand(-noise, noise))});
      const float ang = .8f * s + Rand(-noise, noise);
      t.rotations.push_back({time, math::Quaternion(std::sin(ang * .5f) * .6f, std::sin(ang * .5f) * .8f, 0.f,
                                                    std::cos(ang * .5f))});
      t.scales.push_back({time, math::Float3(1.f + .2f * c * (j % 2), 1.f, 1.f + Rand(-noise, noise) * (j % 3 == 0))});
    }
  }
  return a;
}

static void OptimizerCase(const std::string& name, const RawSkeleton& rawSkel, const RawAnimation& raw,
                          float tolerance, float distance, const std::vector<float>& overrides) {
  Dump d;
  d.Skeleton(rawSkel);
  d.Animation(raw);
  std::vector<float> p = {tolerance, distance};
  p.insert(p.end(), overrides.begin(), overrides.end());  // (joint, tolerance, distance) triplets
  d.Params(p);
  d.Save(name);
  unique_ptr<Skeleton> skel = SkeletonBuilder()(rawSkel);
  if (!skel) Fail("SkeletonBuilder", name);
  AnimationOptimizer opt;
  opt.setting.tolerance = tolerance;
  opt.setting.distance = distance;
  for (size_t i = 0; i + 2 < overrides.size(); i += 3)
    opt.joints_setting_override[static_cast<int>(overrides[i])] =
        AnimationOptimizer::Setting(overrides[i + 1], overrides[i + 2]);
  RawAnimation optimized;
  if (!opt(raw, *skel, &optimized)) Fail("AnimationOptimizer", name);
  unique_ptr<Animation> anim = AnimationBuilder()(optimized);
  if (!anim) Fail("AnimationBuilder", name);
  Out o(name);
  o.ar << *anim;
}

static void Optimizers() {
  const RawSkeleton skel = SkeletonFive();
  const RawAnimation smooth = SmoothAnimation("smooth", skel.num_joints(), 2.f, 30.f, .5f, 0.f);
  const RawAnimation noisy = SmoothAnimation("noisy", skel.num_joints(), 2.f, 30.f, .5f, .002f);
  OptimizerCase("op_default", skel, smooth, 1e-3f, .1f, {});
  OptimizerCase("op_noisy", skel, noisy, 1e-3f, .1f, {});
  OptimizerCase("op_tight", skel, noisy, 1e-5f, .1f, {});
  OptimizerCase("op_loose", skel, noisy, 1e-2f, .5f, {});
  OptimizerCase("op_override", skel, noisy, 1e-3f, .1f, {1, 1e-5f, 1.f, 3, 1e-1f, .01f});
  const RawSkeleton chain = SkeletonChain(12);
  OptimizerCase("op_chain", chain, SmoothAnimation("chain", 12, 1.f, 60.f, .3f, .001f), 1e-3f, .1f, {});
}

static void AdditiveCase(const std::string& name, const RawSkeleton& rawSkel, const RawAnimation& raw,
                         bool skeletonReference) {
  Dump d;
  d.Skeleton(rawSkel);
  d.Animation(raw);
  d.Params({skeletonReference ? 1.f : 0.f});
  d.Save(name);
  AdditiveAnimationBuilder builder;
  RawAnimation additive;
  bool ok;
  if (skeletonReference) {
    std::vector<math::Transform> pose;
    IterateJointsDF(rawSkel, [&](const RawSkeleton::Joint& j, const RawSkeleton::Joint*) {
      pose.push_back(j.transform);
    });
    ok = builder(raw, make_span(pose), &additive);
  } else {
    ok = builder(raw, &additive);
  }
  if (!ok) Fail("AdditiveAnimationBuilder", name);
  unique_ptr<Animation> anim = AnimationBuilder()(additive);
  if (!anim) Fail("AnimationBuilder", name);
  Out o(name);
  o.ar << *anim;
}

static void Additives() {
  const RawSkeleton skel = SkeletonFive();
  const RawAnimation a = RandAnimation("add", skel.num_joints(), 1.f, 0, 5, false);
  AdditiveCase("ad_animation", skel, a, false);
  AdditiveCase("ad_skeleton", skel, a, true);
}

// ---------------------------------------------------------------------------------------------
// Tracks.

static float RandValue(float*) { return Rand(-3, 3); }
static math::Float2 RandValue(math::Float2*) { return math::Float2(Rand(-3, 3), Rand(-3, 3)); }
static math::Float3 RandValue(math::Float3*) { return RandF3(-3, 3); }
static math::Float4 RandValue(math::Float4*) {
  return math::Float4(Rand(-3, 3), Rand(-3, 3), Rand(-3, 3), Rand(-3, 3));
}
static math::Quaternion RandValue(math::Quaternion*) { return RandQuat(); }

template <typename _Raw, typename _Runtime>
static void TrackCase(const std::string& name, uint32_t kind, int keys, bool smooth, bool optimize) {
  _Raw raw;
  raw.name = name.c_str();
  typedef typename _Raw::ValueType V;
  const V base = RandValue(static_cast<V*>(nullptr));
  for (int i = 0; i < keys; ++i) {
    typename _Raw::Keyframe k;
    k.interpolation = (smooth || Next() % 3) ? RawTrackInterpolation::kLinear : RawTrackInterpolation::kStep;
    k.ratio = keys == 1 ? Rand(0, 1) : static_cast<float>(i) / (keys - 1);
    // Smooth tracks repeat the base value most of the time so the optimizer has work to do.
    k.value = (smooth && Next() % 4) ? base : RandValue(static_cast<V*>(nullptr));
    raw.keyframes.push_back(k);
  }
  if (!raw.Validate()) Fail("RawTrack::Validate", name);
  Dump d;
  d.Track(kind, raw);
  d.Params({optimize ? 1.f : 0.f});
  d.Save(name);
  _Raw input = raw;
  if (optimize) {
    _Raw optimized;
    if (!TrackOptimizer()(raw, &optimized)) Fail("TrackOptimizer", name);
    input = optimized;
  }
  unique_ptr<_Runtime> track = TrackBuilder()(input);
  if (!track) Fail("TrackBuilder", name);
  Out o(name);
  o.ar << *track;
}

static void Tracks() {
  TrackCase<RawFloatTrack, FloatTrack>("tr_float", 3, 9, false, false);
  TrackCase<RawFloat2Track, Float2Track>("tr_float2", 4, 7, false, false);
  TrackCase<RawFloat3Track, Float3Track>("tr_float3", 5, 6, false, false);
  TrackCase<RawFloat4Track, Float4Track>("tr_float4", 6, 5, false, false);
  TrackCase<RawQuaternionTrack, QuaternionTrack>("tr_quat", 7, 8, false, false);
  TrackCase<RawFloatTrack, FloatTrack>("tr_float_single", 3, 1, false, false);
  TrackCase<RawFloatTrack, FloatTrack>("tr_float_opt", 3, 40, true, true);
  TrackCase<RawFloat2Track, Float2Track>("tr_float2_opt", 4, 40, true, true);
  TrackCase<RawFloat3Track, Float3Track>("tr_float3_opt", 5, 40, true, true);
  TrackCase<RawFloat4Track, Float4Track>("tr_float4_opt", 6, 40, true, true);
  TrackCase<RawQuaternionTrack, QuaternionTrack>("tr_quat_opt", 7, 40, true, true);
  {  // Empty track.
    RawFloat3Track raw;
    raw.name = "empty";
    Dump d;
    d.Track(5, raw);
    d.Params({0.f});
    d.Save("tr_float3_empty");
    unique_ptr<Float3Track> t = TrackBuilder()(raw);
    if (!t) Fail("TrackBuilder", "tr_float3_empty");
    Out o("tr_float3_empty");
    o.ar << *t;
  }
}

// ---------------------------------------------------------------------------------------------
// Motion extraction. Params: root joint, then position then rotation settings as
// (x, y, z, reference, bake, loop); reference 0 absolute, 1 skeleton, 2 animation.
// Expected archive: baked animation, position track, rotation track.

static void MotionCase(const std::string& name, const RawSkeleton& rawSkel, const RawAnimation& raw,
                       const MotionExtractor::Settings& pos, const MotionExtractor::Settings& rot) {
  Dump d;
  d.Skeleton(rawSkel);
  d.Animation(raw);
  auto push = [](std::vector<float>& p, const MotionExtractor::Settings& s) {
    p.push_back(s.x); p.push_back(s.y); p.push_back(s.z);
    p.push_back(static_cast<float>(static_cast<int>(s.reference)));
    p.push_back(s.bake); p.push_back(s.loop);
  };
  std::vector<float> p = {0.f};
  push(p, pos);
  push(p, rot);
  d.Params(p);
  d.Save(name);
  unique_ptr<Skeleton> skel = SkeletonBuilder()(rawSkel);
  if (!skel) Fail("SkeletonBuilder", name);
  MotionExtractor ex;
  ex.position_settings = pos;
  ex.rotation_settings = rot;
  RawFloat3Track position;
  RawQuaternionTrack rotation;
  RawAnimation baked;
  if (!ex(raw, *skel, &position, &rotation, &baked)) Fail("MotionExtractor", name);
  unique_ptr<Animation> anim = AnimationBuilder()(baked);
  unique_ptr<Float3Track> pt = TrackBuilder()(position);
  unique_ptr<QuaternionTrack> rt = TrackBuilder()(rotation);
  if (!anim || !pt || !rt) Fail("build", name);
  Out o(name);
  o.ar << *anim;
  o.ar << *pt;
  o.ar << *rt;
}

static void Motions() {
  const RawSkeleton skel = SkeletonFive();
  RawAnimation a = SmoothAnimation("walk", skel.num_joints(), 2.f, 30.f, .3f, 0.f);
  // Root travels forward along z and turns around y.
  for (auto& k : a.tracks[0].translations) k.value.z += 1.5f * k.time;
  for (auto& k : a.tracks[0].rotations) {
    const float ang = .4f * k.time;
    k.value = math::Quaternion(0.f, std::sin(ang * .5f), 0.f, std::cos(ang * .5f));
  }
  typedef MotionExtractor::Reference R;
  const MotionExtractor def;
  MotionCase("mo_default", skel, a, def.position_settings, def.rotation_settings);
  MotionCase("mo_nobake_loop", skel, a, {true, false, true, R::kSkeleton, false, true},
             {false, true, false, R::kSkeleton, false, true});
  MotionCase("mo_absolute", skel, a, {true, true, true, R::kAbsolute, true, false},
             {true, true, true, R::kAbsolute, true, false});
  MotionCase("mo_animation", skel, a, {true, false, true, R::kAnimation, true, true},
             {false, true, false, R::kAnimation, true, false});
}

// ---------------------------------------------------------------------------------------------
// Optimizer cases on real data (raw archives written by gltf2ozz).

static void RealOptimizer(const char* skelPath, const char* animPath, const std::string& name) {
  RawSkeleton rawSkel;
  RawAnimation raw;
  {
    io::File f(skelPath, "rb");
    io::IArchive ar(&f);
    if (!ar.TestTag<RawSkeleton>()) Fail("raw skeleton tag", name);
    ar >> rawSkel;
  }
  {
    io::File f(animPath, "rb");
    io::IArchive ar(&f);
    if (!ar.TestTag<RawAnimation>()) Fail("raw animation tag", name);
    ar >> raw;
  }
  OptimizerCase("op_" + name, rawSkel, raw, 1e-3f, .1f, {});
}

int main(int argc, char** argv) {
  if (argc < 2) {
    std::fprintf(stderr, "usage: offline_gen <out-dir> [<raw-skeleton> <raw-animation> <name>]...\n");
    return 1;
  }
  g_out = argv[1];
  Skeletons();
  Animations();
  Optimizers();
  Additives();
  Tracks();
  Motions();
  for (int i = 2; i + 2 < argc; i += 3) RealOptimizer(argv[i], argv[i + 1], argv[i + 2]);
  return 0;
}
