// lint:allow(no-format-in-hotpath): dev-only live IPC diagnostic response formatting
/// KDL wire codec and profiler/oracle formatters for `engine.devtools.live_ipc`.
module engine.devtools.live_ipc_cmd;

@safe:

version (Posix) {
    version (NoLiveIpc) {
        enum bool LIVE_IPC_CMD_ENABLED = false;
    } else version (StaticSDLDeps) {
        enum bool LIVE_IPC_CMD_ENABLED = false;
    } else version (DawnforgeLiveIpc) {
        enum bool LIVE_IPC_CMD_ENABLED = true;
    } else debug {
        enum bool LIVE_IPC_CMD_ENABLED = true;
    } else {
        enum bool LIVE_IPC_CMD_ENABLED = false;
    }
} else {
    enum bool LIVE_IPC_CMD_ENABLED = false;
}

static if (LIVE_IPC_CMD_ENABLED):

import std.algorithm : min, sort;
import std.array : appender;
import std.conv : to;
import std.format : format, formattedWrite;
import std.string : strip;

import engine.devtools.profiler : ZoneKind, ZoneReport;
import engine.devtools.world_oracle :
    FixedText, VisibilityStatus, WorldReport, visibilityLabel, warningCodeName;
import engine.gpu.frame_stats : GpuFrameStats;
import engine.scene.kdl : KdlDocument, KdlParseException, KdlValue, KdlValueKind, parseKdl;

enum LiveRequestKind : ubyte {
    unknown = 0,
    inspect,
    shot,
    profile,
    pause,
    resume,
    step,
    set,
    quit,
}

struct LiveRequest {
    LiveRequestKind kind = LiveRequestKind.unknown;
    bool kdlFormat = false;
    uint shotWidth = 512;
    uint shotHeight = 288;
    uint frames = 60;
    FixedText!512 shotPathBuf;
    FixedText!128 entitySpecBuf;
    FixedText!128 fieldSpecBuf;
    FixedText!256 valueSpecBuf;
    FixedText!256 errorBuf;

    string shotPath() const return pure @safe { return shotPathBuf.slice().idup; }
    string entitySpec() const return pure @safe { return entitySpecBuf.slice().idup; }
    string fieldSpec() const return pure @safe { return fieldSpecBuf.slice().idup; }
    string valueSpec() const return pure @safe { return valueSpecBuf.slice().idup; }
    string error() const return pure @safe { return errorBuf.slice().idup; }
}

struct ProfileGpuTotals {
    ulong renderPasses;
    ulong computePasses;
    ulong draws;
    ulong dispatches;
    ulong setPipeline;
    ulong setBindGroup;
    ulong setBuffer;
    ulong bufferWrites;
    ulong bufferWriteBytes;
    ulong textureWrites;

    void add(GpuFrameStats s) pure nothrow @nogc {
        renderPasses += s.renderPasses;
        computePasses += s.computePasses;
        draws += s.draws;
        dispatches += s.dispatches;
        setPipeline += s.setPipeline;
        setBindGroup += s.setBindGroup;
        setBuffer += s.setBuffer;
        bufferWrites += s.bufferWrites;
        bufferWriteBytes += s.bufferWriteBytes;
        textureWrites += s.textureWrites;
    }
}

string kdlEscapeString(scope const(char)[] s) pure @safe {
    auto buf = appender!string();
    foreach (char c; s) {
        switch (c) {
            case '"':  buf.put(`\"`); break;
            case '\\': buf.put(`\\`); break;
            case '\n': buf.put(`\n`); break;
            case '\r': buf.put(`\r`); break;
            case '\t': buf.put(`\t`); break;
            default:
                if (cast(ubyte) c < 0x20)
                    formattedWrite(buf, `\u%04x`, cast(uint) c);
                else
                    buf.put(c);
                break;
        }
    }
    return buf.data;
}

string formatKdlOk(scope const(char)[] props, scope const(char)[] text) pure @safe {
    auto buf = appender!string();
    buf.put("ok");
    if (props.length > 0) {
        buf.put(' ');
        buf.put(props);
    }
    if (text.length > 0) {
        buf.put(` text="`);
        buf.put(kdlEscapeString(text));
        buf.put('"');
    }
    buf.put('\n');
    return buf.data;
}

string formatKdlErr(scope const(char)[] msg) pure @safe {
    return `err msg="` ~ kdlEscapeString(msg) ~ "\"\n";
}

string formatStepOk(uint frameCounter, bool paused) pure @safe {
    return formatKdlOk(
        format("frame=%s paused=%s", frameCounter, paused ? "true" : "false"),
        format("stepped to frame %s", frameCounter));
}

string formatPauseOk(uint frameCounter, bool paused) pure @safe {
    return formatKdlOk(
        format("paused=%s frame=%s", paused ? "true" : "false", frameCounter),
        format("%s at frame %s", paused ? "paused" : "resumed", frameCounter));
}

string formatInspectOk(uint frameCounter, bool paused, scope const(char)[] text) pure @safe {
    return formatKdlOk(format("frame=%s paused=%s", frameCounter, paused ? "true" : "false"), text);
}

string formatShotOk(string outPath, uint w, uint h) pure @safe {
    return formatKdlOk(
        format(`path="%s" width=%s height=%s`, kdlEscapeString(outPath), w, h),
        format("shot: %s (%ux%u)", outPath, w, h));
}

string formatProfileOk(uint frames, scope const(char)[] report) pure @safe {
    return formatKdlOk(format("frames=%s", frames), report);
}

LiveRequest parseLiveRequest(scope const(char)[] line) @safe {
    LiveRequest req;
    const trimmed = line.strip();
    if (trimmed.length == 0) {
        req.errorBuf.set("empty request");
        return req;
    }

    KdlDocument doc;
    try {
        doc = parseKdl(trimmed.idup);
    } catch (KdlParseException e) {
        req.errorBuf.set("invalid KDL request: " ~ e.msg);
        return req;
    }
    if (doc.nodes.length != 1) {
        req.errorBuf.set("expected single KDL command node");
        return req;
    }

    const node = &doc.nodes[0];
    switch (node.name) {
        case "inspect":
            req.kind = LiveRequestKind.inspect;
            foreach (ref const p; node.props) {
                if (p.key == "format" && (p.value.strVal == "kdl" || p.value.strVal == "text")) {
                    req.kdlFormat = p.value.strVal == "kdl";
                } else if (p.key == "kdl" && p.value.kind == KdlValueKind.bool_) {
                    req.kdlFormat = p.value.boolVal;
                }
            }
            return req;

        case "shot":
            req.kind = LiveRequestKind.shot;
            if (node.args.length < 1 || node.args[0].value.strVal.length == 0) {
                req.errorBuf.set("shot requires output path argument");
                return req;
            }
            req.shotPathBuf.set(node.args[0].value.strVal);
            foreach (ref const p; node.props) {
                if (p.key == "width" && p.value.isNumber() && p.value.asDouble() >= 1)
                    req.shotWidth = cast(uint) p.value.asDouble();
                else if (p.key == "height" && p.value.isNumber() && p.value.asDouble() >= 1)
                    req.shotHeight = cast(uint) p.value.asDouble();
            }
            return req;

        case "profile":
            req.kind = LiveRequestKind.profile;
            req.frames = 60;
            if (node.args.length >= 1 && node.args[0].value.isNumber()) {
                immutable f = cast(long) node.args[0].value.asDouble();
                if (f <= 0 || f > 3600) {
                    req.errorBuf.set("profile frames must be in 1..3600");
                    return req;
                }
                req.frames = cast(uint) f;
            }
            foreach (ref const p; node.props) {
                if (p.key == "frames" && p.value.isNumber()) {
                    immutable f = cast(long) p.value.asDouble();
                    if (f <= 0 || f > 3600) {
                        req.errorBuf.set("profile frames must be in 1..3600");
                        return req;
                    }
                    req.frames = cast(uint) f;
                }
            }
            return req;

        case "pause":
            req.kind = LiveRequestKind.pause;
            return req;

        case "resume":
            req.kind = LiveRequestKind.resume;
            return req;

        case "step":
            req.kind = LiveRequestKind.step;
            req.frames = 1;
            if (node.args.length >= 1) {
                if (!node.args[0].value.isNumber()) {
                    req.errorBuf.set("step count must be a positive integer");
                    return req;
                }
                immutable n = cast(long) node.args[0].value.asDouble();
                if (n <= 0 || n > 100_000) {
                    req.errorBuf.set("step count must be in 1..100000");
                    return req;
                }
                req.frames = cast(uint) n;
            }
            return req;

        case "set":
            req.kind = LiveRequestKind.set;
            if (node.args.length == 2) {
                req.fieldSpecBuf.set(kdlArgAsString(node.args[0].value));
                req.valueSpecBuf.set(kdlArgAsString(node.args[1].value));
            } else if (node.args.length >= 3) {
                req.entitySpecBuf.set(kdlArgAsString(node.args[0].value));
                req.fieldSpecBuf.set(kdlArgAsString(node.args[1].value));
                req.valueSpecBuf.set(kdlArgAsString(node.args[2].value));
            } else {
                req.errorBuf.set("set requires <entity> <component.field> <value> (or <tunable> <value>)");
            }
            return req;

        case "quit":
            req.kind = LiveRequestKind.quit;
            return req;

        default:
            req.errorBuf.set("unknown live command `" ~ node.name ~ "`");
            return req;
    }
}

private string kdlArgAsString(ref const KdlValue v) pure @safe {
    final switch (v.kind) {
        case KdlValueKind.string_:
        case KdlValueKind.ident:
            return v.strVal;
        case KdlValueKind.int_:
            return v.intVal.to!string();
        case KdlValueKind.float_:
            return v.floatVal.to!string();
        case KdlValueKind.bool_:
            return v.boolVal ? "true" : "false";
        case KdlValueKind.tuple:
            auto buf = appender!string();
            foreach (i, d; v.tupleVals) {
                if (i > 0) buf.put(',');
                formattedWrite(buf, "%g", d);
            }
            return buf.data;
    }
}

string formatOracleKdl(ref const WorldReport r, bool paused) @safe {
    auto buf = appender!string();
    formattedWrite(buf,
        "world frame=%s time=%.2f dt=%.4f seed=%s paused=%s entities=%s visible=%s draws=%s lights=%s gc_bytes=%s frame_ms=%.2f {\n",
        r.metrics.frame, r.metrics.timeSec, r.metrics.dt, r.metrics.seed,
        paused ? "true" : "false",
        r.metrics.totalEntities, r.metrics.visibleEntities, r.metrics.draws,
        r.metrics.dirLights + r.metrics.pointLights + r.metrics.spotLights,
        r.metrics.gcBytes, r.metrics.frameMs);

    const camName = r.camera.name();
    formattedWrite(buf,
        `    camera "%s" pos=(%.2f, %.2f, %.2f) look=(%.2f, %.2f, %.2f) fov=%.0f aspect=%.2f` ~ "\n",
        kdlEscapeString(camName.length > 0 ? camName : "default_cam"),
        r.camera.position.x, r.camera.position.y, r.camera.position.z,
        r.camera.lookAt.x, r.camera.lookAt.y, r.camera.lookAt.z,
        r.camera.fovYDeg, r.camera.aspect);

    foreach (ref e; r.entities) {
        formattedWrite(buf,
            `    entity %s "%s" pos=(%.2f, %.2f, %.2f) aabb=(%.2f, %.2f, %.2f) vis=%s cov=%.1f dist=%.1f` ~ "\n",
            e.id, kdlEscapeString(e.name()),
            e.position.x, e.position.y, e.position.z,
            e.aabbSize.x, e.aabbSize.y, e.aabbSize.z,
            visibilityLabel(e.visibility), e.coveragePct, e.distance);
    }

    foreach (ref w; r.warnings) {
        formattedWrite(buf, `    warning %s "%s"` ~ "\n",
            warningCodeName(w.code), kdlEscapeString(w.message()));
    }
    buf.put("}");
    return buf.data;
}

string formatProfileReport(uint frames, const(ZoneReport)[] rows, ref const ProfileGpuTotals totals) @safe {
    auto buf = appender!string();
    immutable double denom = frames > 0 ? cast(double) frames : 1.0;

    ZoneReport[] cpuRows;
    ZoneReport[] gpuRows;
    foreach (ref const r; rows) {
        if (r.kind == ZoneKind.gpu)
            gpuRows ~= r;
        else if (r.kind == ZoneKind.cpu || r.kind == ZoneKind.sample)
            cpuRows ~= r;
    }
    cpuRows.sort!((a, b) => a.meanMs > b.meanMs);
    gpuRows.sort!((a, b) => a.meanMs > b.meanMs);

    formattedWrite(buf, "[profile frames=%s]\n", frames);
    buf.put("cpu_zones:\n");
    if (cpuRows.length == 0) {
        buf.put("  (none)\n");
    } else {
        foreach (i; 0 .. min(cpuRows.length, size_t(10))) {
            const z = &cpuRows[i];
            formattedWrite(buf, "  %-28s mean=%.3fms p95=%.3fms max=%.3fms calls=%.1f\n",
                z.name(), z.meanMs, z.p95, z.maxMs, z.callsPerFrame);
        }
    }

    if (gpuRows.length > 0) {
        buf.put("gpu_zones:\n");
        foreach (i; 0 .. min(gpuRows.length, size_t(10))) {
            const z = &gpuRows[i];
            formattedWrite(buf, "  %-28s mean=%.3fms p95=%.3fms max=%.3fms\n",
                z.name(), z.meanMs, z.p95, z.maxMs);
        }
    }

    formattedWrite(buf,
        "wgpu_avg: rpass=%.1f cpass=%.1f draws=%.1f dispatches=%.1f pipe=%.1f bg=%.1f buf=%.1f wr_buf=%.1f wr_kb=%.1f wr_tex=%.1f",
        totals.renderPasses / denom,
        totals.computePasses / denom,
        totals.draws / denom,
        totals.dispatches / denom,
        totals.setPipeline / denom,
        totals.setBindGroup / denom,
        totals.setBuffer / denom,
        totals.bufferWrites / denom,
        (totals.bufferWriteBytes / 1024.0) / denom,
        totals.textureWrites / denom);
    return buf.data;
}
