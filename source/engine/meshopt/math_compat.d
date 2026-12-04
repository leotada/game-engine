/// Compatibility helper for taking `core.stdc.math` function pointers across DMD/Linux and LDC/Windows.
module engine.meshopt.math_compat;

@safe:

/// Resolve `fn` pointer whether `core.stdc.math` exposes it as a C function or a template (LDC Windows).
package(engine.meshopt) auto libmPtr(alias fn)() pure nothrow @nogc @trusted {
    static if (__traits(isTemplate, fn))
        return &fn!();
    else
        return &fn;
}
