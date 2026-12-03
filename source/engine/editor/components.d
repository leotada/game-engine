/// Backward-compatible re-export of runtime scene components for editor code.
module engine.editor.components;

public import engine.runtime.components;

/// Editor ECS registry alias (same POD components as `RuntimeWorld`).
alias EditorWorld = RuntimeWorld;
