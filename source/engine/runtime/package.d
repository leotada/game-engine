/// Canonical code-first game runtime facade (`import engine.runtime;`).
module engine.runtime;

public import engine.runtime.components;
public import engine.runtime.lighting;
public import engine.runtime.scene_load;
public import engine.runtime.physics_sim;
public import engine.runtime.scene_renderer;
public import engine.runtime.builder;
public import engine.runtime.game_app;

// Convenience core types commonly used alongside `GameApp` and `worldBuilder`.
public import engine.core.clock : GameClock;
public import engine.ecs.scene_world : SceneWorld;
public import engine.ecs.store : EntityId, noEntity;
public import engine.graphics.types : Color4;
public import engine.math.mat : Mat4;
public import engine.math.quat : Quat;
public import engine.math.vec : Vec3;
public import engine.platform.input : Key, MouseButton;
public import engine.scene.graph : Transform;
public import engine.scene.light : Light, LightType;
