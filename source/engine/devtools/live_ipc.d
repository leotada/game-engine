/// Optional local Unix-socket live IPC server (`engine.devtools.live_ipc`) for
/// zero-MCP runtime inspection, frame-stepping, profiling, screenshots, and
/// reflected-property / tunable tweaking. Compiled out of release & static builds.
module engine.devtools.live_ipc;

@safe:

enum string DEFAULT_LIVE_IPC_SOCKET = "/tmp/dawnforge.sock";

version (Posix) {
    version (NoLiveIpc) {
        enum bool LIVE_IPC_ENABLED = false;
    } else version (StaticSDLDeps) {
        enum bool LIVE_IPC_ENABLED = false;
    } else version (DawnforgeLiveIpc) {
        enum bool LIVE_IPC_ENABLED = true;
    } else debug {
        enum bool LIVE_IPC_ENABLED = true;
    } else {
        enum bool LIVE_IPC_ENABLED = false;
    }
} else {
    enum bool LIVE_IPC_ENABLED = false;
}

static if (LIVE_IPC_ENABLED):

import core.stdc.errno : EAGAIN, ECONNREFUSED, errno, EWOULDBLOCK;
import core.sys.posix.fcntl : F_GETFL, F_SETFL, fcntl, O_NONBLOCK;
import core.sys.posix.poll : nfds_t, poll, pollfd, POLLIN;
import core.sys.posix.sys.socket :
    accept, AF_UNIX, bind, connect, listen, MSG_NOSIGNAL, recv,
    send, sockaddr, SOCK_STREAM, socket, socklen_t;
version (linux) {
    import core.sys.linux.sys.socket : MSG_DONTWAIT;
} else {
    private enum int MSG_DONTWAIT = 0;
}
import core.sys.posix.sys.stat : chmod, lstat, S_ISSOCK, stat_t;
import core.sys.posix.sys.types : ssize_t;
import core.sys.posix.sys.un : sockaddr_un;
import core.sys.posix.unistd : close, unlink;

import engine.core.log : err, info, warn;
import engine.devtools.contact_sheet : saveContactSheetPng;
import engine.devtools.live_ipc_cmd :
    formatInspectOk, formatKdlErr, formatKdlOk, formatOracleKdl, formatPauseOk,
    formatProfileOk, formatProfileReport, formatShotOk, formatStepOk,
    LiveRequest, LiveRequestKind, parseLiveRequest, ProfileGpuTotals;
import engine.devtools.live_ipc_set : applyLiveSet;
import engine.devtools.profiler :
    enableProfiler, profilerEnabled, profilerReport, resetProfilerStats;
import engine.devtools.world_oracle :
    FixedText, formatOracleText, inspectWorld, OracleOptions, WorldReport;
import engine.gpu.frame_stats : gpuFrameStats;
import engine.runtime.game_app : GameApp;

private enum uint IPC_MAX_PROFILE_FRAMES = 3600;

/// Non-blocking single-threaded `AF_UNIX` stream socket server polled once per frame.
struct LiveIpcServer {
    private int _listenFd = -1;
    private int _clientFd = -1;
    private int _pendingClientFd = -1;

    private char[108] _sockPathBuf = 0;
    private size_t _sockPathLen = 0;

    private char[4096] _rxBuf = 0;
    private size_t _rxLen = 0;

    // Deferred single-client command state
    private bool _pendingStep = false;
    private bool _pendingShot = false;
    private bool _shotCaptureArmed = false;
    private FixedText!512 _pendingShotPath;
    private uint _pendingShotW = 512;
    private uint _pendingShotH = 288;

    private bool _pendingProfile = false;
    private uint _profileTargetFrames = 0;
    private uint _profileCollectedFrames = 0;
    private bool _profilePrevEnabled = false;
    private ProfileGpuTotals _profileGpu;

    @disable this(this);

    ~this() {
        close();
    }

    bool active() const pure nothrow @nogc {
        return _listenFd >= 0;
    }

    const(char)[] socketPath() const return pure nothrow @nogc {
        return _sockPathBuf[0 .. _sockPathLen];
    }

    bool hasPendingWork() const pure nothrow @nogc {
        return _pendingStep || _pendingShot || _pendingProfile;
    }

    bool wantsCapture() const pure nothrow @nogc {
        return _pendingShot && !_shotCaptureArmed;
    }

    bool needsRenderThisFrame() const pure nothrow @nogc {
        return _pendingShot || _pendingProfile || _pendingStep;
    }

    void markCaptureArmed() pure nothrow @nogc {
        _shotCaptureArmed = true;
    }

    /// Bind and listen on a local `AF_UNIX` socket with `0600` permissions.
    bool open(scope const(char)[] path) @trusted {
        close();

        if (path.length == 0)
            path = DEFAULT_LIVE_IPC_SOCKET;
        if (path.length >= _sockPathBuf.length) {
            err("LiveIPC: socket path too long (max 107 bytes)");
            return false;
        }

        _sockPathBuf[] = 0;
        _sockPathBuf[0 .. path.length] = path[];
        _sockPathBuf[path.length] = '\0';
        _sockPathLen = path.length;

        if (!cleanupStaleSocket(_sockPathBuf.ptr, path)) {
            _sockPathLen = 0;
            return false;
        }

        immutable int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            err("LiveIPC: socket(AF_UNIX) failed");
            _sockPathLen = 0;
            return false;
        }

        if (!setNonBlocking(fd)) {
            .close(fd);
            _sockPathLen = 0;
            return false;
        }

        sockaddr_un addr;
        addr.sun_family = AF_UNIX;
        addr.sun_path[] = 0;
        foreach (i; 0 .. path.length)
            addr.sun_path[i] = cast(byte) path[i];

        if (bind(fd, cast(const(sockaddr)*) &addr, cast(socklen_t) sockaddr_un.sizeof) != 0) {
            err("LiveIPC: bind failed on ", path);
            .close(fd);
            _sockPathLen = 0;
            return false;
        }

        if (chmod(_sockPathBuf.ptr, 0b110_000_000) != 0) { // 0600
            warn("LiveIPC: chmod(0600) failed on ", path);
        }

        if (listen(fd, 4) != 0) {
            err("LiveIPC: listen failed on ", path);
            .close(fd);
            unlink(_sockPathBuf.ptr);
            _sockPathLen = 0;
            return false;
        }

        _listenFd = fd;
        info("LiveIPC: listening on ", path);
        return true;
    }

    /// Close all sockets and unlink the bound socket path. Idempotent.
    void close() nothrow @nogc @trusted {
        if (_pendingClientFd >= 0) {
            .close(_pendingClientFd);
            _pendingClientFd = -1;
        }
        if (_clientFd >= 0) {
            .close(_clientFd);
            _clientFd = -1;
        }
        if (_listenFd >= 0) {
            .close(_listenFd);
            _listenFd = -1;
        }
        if (_sockPathLen > 0) {
            unlink(_sockPathBuf.ptr);
            _sockPathBuf[] = 0;
            _sockPathLen = 0;
        }
        _rxLen = 0;
        _pendingStep = false;
        _pendingShot = false;
        _shotCaptureArmed = false;
        _pendingProfile = false;
    }

    /// Sleep up to `timeoutMs` waiting for an incoming connection or client data (used when paused headless).
    void waitForEvent(int timeoutMs) nothrow @nogc @trusted {
        if (_listenFd < 0 || timeoutMs <= 0)
            return;
        pollfd[2] fds;
        nfds_t count = 0;
        if (_clientFd >= 0) {
            fds[count].fd = _clientFd;
            fds[count].events = POLLIN;
            count++;
        } else {
            fds[count].fd = _listenFd;
            fds[count].events = POLLIN;
            count++;
        }
        .poll(fds.ptr, count, timeoutMs);
    }

    /// Poll once per frame: accepts client, reads single `\n`-terminated line, dispatches command.
    void poll(ref GameApp game) @trusted {
        if (_listenFd < 0)
            return;

        // Do not accept new commands while a deferred blocking command (step/shot/profile) is in flight.
        if (hasPendingWork())
            return;

        if (_clientFd < 0) {
            pollfd pfd;
            pfd.fd = _listenFd;
            pfd.events = POLLIN;
            if (.poll(&pfd, 1, 0) <= 0 || (pfd.revents & POLLIN) == 0)
                return;

            immutable int cfd = accept(_listenFd, null, null);
            if (cfd < 0)
                return;
            setNonBlocking(cfd);
            _clientFd = cfd;
            _rxLen = 0;
        }

        while (_clientFd >= 0) {
            if (_rxLen >= _rxBuf.length) {
                sendAndCloseClient(_clientFd, formatKdlErr("request exceeds 4096 bytes"));
                _clientFd = -1;
                _rxLen = 0;
                return;
            }

            immutable ssize_t n = recv(_clientFd, _rxBuf.ptr + _rxLen, _rxBuf.length - _rxLen, MSG_DONTWAIT);
            if (n > 0) {
                _rxLen += cast(size_t) n;
                if (tryFindNewline(lineLen)) {
                    immutable line = _rxBuf[0 .. lineLen].idup;
                    _rxLen = 0;
                    handleRequestLine(line, game);
                    return;
                }
                continue;
            }
            if (n == 0) {
                .close(_clientFd);
                _clientFd = -1;
                _rxLen = 0;
                return;
            }
            immutable int e = errno;
            if (e == EAGAIN || e == EWOULDBLOCK)
                return;
            .close(_clientFd);
            _clientFd = -1;
            _rxLen = 0;
            return;
        }
    }

    /// Called at the end of a frame (after GPU `endFrame` or CPU step) to finish deferred commands.
    void onFrameEnd(ref GameApp game) @trusted {
        if (_listenFd < 0)
            return;

        if (_pendingStep) {
            _pendingStep = false;
            sendAndCloseClient(_pendingClientFd, formatStepOk(game.frameCounter, game.simPaused));
            _pendingClientFd = -1;
            return;
        }

        if (_pendingShot) {
            if (!game.hasGpu()) {
                _pendingShot = false;
                _shotCaptureArmed = false;
                sendAndCloseClient(_pendingClientFd, formatKdlErr("shot requires GPU (--headless-gpu or windowed)"));
                _pendingClientFd = -1;
                return;
            }
            if (_shotCaptureArmed && game.app.renderer.captureReady()) {
                uint cw = 0, ch = 0;
                auto px = game.app.readCapture(cw, ch);
                immutable outPath = _pendingShotPath.slice().idup;
                immutable uint tw = _pendingShotW;
                immutable uint th = _pendingShotH;
                _pendingShot = false;
                _shotCaptureArmed = false;

                if (px.length == 0 || cw == 0 || ch == 0) {
                    sendAndCloseClient(_pendingClientFd, formatKdlErr("GPU readback returned empty frame"));
                    _pendingClientFd = -1;
                    return;
                }
                const(ubyte)[][1] views = [px];
                if (!saveContactSheetPng(outPath, views[], cw, ch, tw, th)) {
                    sendAndCloseClient(_pendingClientFd, formatKdlErr("failed to write PNG: " ~ outPath));
                    _pendingClientFd = -1;
                    return;
                }

                sendAndCloseClient(_pendingClientFd, formatShotOk(outPath, tw, th));
                _pendingClientFd = -1;
                return;
            }
        }

        if (_pendingProfile) {
            if (game.hasGpu()) {
                _profileGpu.add(gpuFrameStats());
            }
            _profileCollectedFrames++;
            if (_profileCollectedFrames >= _profileTargetFrames) {
                auto rows = profilerReport();
                enableProfiler(_profilePrevEnabled);
                immutable report = formatProfileReport(_profileCollectedFrames, rows, _profileGpu);
                _pendingProfile = false;
                sendAndCloseClient(_pendingClientFd, formatProfileOk(_profileCollectedFrames, report));
                _pendingClientFd = -1;
            }
        }
    }

    private size_t lineLen = 0;

    private bool tryFindNewline(out size_t idx) const pure nothrow @nogc {
        foreach (i; 0 .. _rxLen) {
            if (_rxBuf[i] == '\n') {
                idx = i;
                return true;
            }
        }
        return false;
    }

    private void handleRequestLine(string line, ref GameApp game) @trusted {
        auto req = parseLiveRequest(line);
        if (req.error.length > 0) {
            sendAndCloseClient(_clientFd, formatKdlErr(req.error));
            _clientFd = -1;
            return;
        }

        final switch (req.kind) {
            case LiveRequestKind.unknown:
                sendAndCloseClient(_clientFd, formatKdlErr("unknown command"));
                _clientFd = -1;
                break;

            case LiveRequestKind.inspect:
                auto rep = buildWorldReport(game);
                immutable text = req.kdlFormat
                    ? formatOracleKdl(rep, game.simPaused)
                    : formatOracleText(rep);
                sendAndCloseClient(_clientFd, formatInspectOk(rep.metrics.frame, game.simPaused, text));
                _clientFd = -1;
                break;

            case LiveRequestKind.pause:
                game.simPaused = true;
                game.pendingStepCount = 0;
                sendAndCloseClient(_clientFd, formatPauseOk(game.frameCounter, true));
                _clientFd = -1;
                break;

            case LiveRequestKind.resume:
                game.simPaused = false;
                game.pendingStepCount = 0;
                sendAndCloseClient(_clientFd, formatPauseOk(game.frameCounter, false));
                _clientFd = -1;
                break;

            case LiveRequestKind.step:
                game.simPaused = true;
                game.pendingStepCount = req.frames;
                _pendingStep = true;
                _pendingClientFd = _clientFd;
                _clientFd = -1;
                break;

            case LiveRequestKind.shot:
                if (!game.hasGpu()) {
                    sendAndCloseClient(_clientFd, formatKdlErr("shot requires GPU (--headless-gpu or windowed)"));
                    _clientFd = -1;
                    break;
                }
                _pendingShot = true;
                _shotCaptureArmed = false;
                _pendingShotPath.set(req.shotPath);
                _pendingShotW = req.shotWidth;
                _pendingShotH = req.shotHeight;
                _pendingClientFd = _clientFd;
                _clientFd = -1;
                break;

            case LiveRequestKind.profile:
                _profilePrevEnabled = profilerEnabled();
                enableProfiler(true);
                resetProfilerStats();
                _profileGpu = ProfileGpuTotals.init;
                _profileCollectedFrames = 0;
                _profileTargetFrames = req.frames > IPC_MAX_PROFILE_FRAMES ? IPC_MAX_PROFILE_FRAMES : req.frames;
                _pendingProfile = true;
                _pendingClientFd = _clientFd;
                _clientFd = -1;
                break;

            case LiveRequestKind.set:
                string summary, errMsg;
                if (!applyLiveSet(game, req.entitySpec, req.fieldSpec, req.valueSpec, summary, errMsg)) {
                    sendAndCloseClient(_clientFd, formatKdlErr(errMsg));
                } else {
                    sendAndCloseClient(_clientFd, formatKdlOk("", summary));
                }
                _clientFd = -1;
                break;

            case LiveRequestKind.quit:
                sendAndCloseClient(_clientFd, formatKdlOk("", "quitting"));
                _clientFd = -1;
                game.close();
                break;
        }
    }

    private static WorldReport buildWorldReport(ref GameApp game) @trusted {
        OracleOptions opts;
        opts.frame = game.frameCounter;
        opts.timeSec = game.simTimeSec;
        opts.dt = game.clock.fixedDt;
        opts.seed = game.rngSeed;
        opts.frameMs = game.lastFrameMs;
        opts.viewportW = game.viewportWidth();
        opts.viewportH = game.viewportHeight();
        opts.draws = game.hasGpu() ? gpuFrameStats().draws : 0;
        opts.hasLightingPreset = game.lights.hasLightingPreset;
        return inspectWorld(game.world, opts, game.hasGpu() ? &game.renderer : null);
    }
}

/// Poll `server` once per frame from `GameApp.stepFrame` (no-op when inactive).
void pollGameAppIpc(ref LiveIpcServer server, ref GameApp game) @trusted {
    if (server.active())
        server.poll(game);
}

private bool setNonBlocking(int fd) nothrow @nogc @trusted {
    immutable int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return false;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

private bool cleanupStaleSocket(const(char)* cPath, scope const(char)[] path) nothrow @nogc @trusted {
    stat_t st;
    if (lstat(cPath, &st) != 0)
        return true; // does not exist

    if (!S_ISSOCK(st.st_mode)) {
        err("LiveIPC: path exists and is not a socket: ", path);
        return false;
    }

    // Probe whether another live server is actively listening.
    immutable int probe = socket(AF_UNIX, SOCK_STREAM, 0);
    if (probe >= 0) {
        sockaddr_un addr;
        addr.sun_family = AF_UNIX;
        addr.sun_path[] = 0;
        foreach (i; 0 .. path.length)
            addr.sun_path[i] = cast(byte) path[i];
        immutable int rc = connect(probe, cast(const(sockaddr)*) &addr, cast(socklen_t) sockaddr_un.sizeof);
        immutable int errNo = errno;
        .close(probe);
        if (rc == 0) {
            err("LiveIPC: another instance is already listening on ", path);
            return false;
        }
        if (errNo != ECONNREFUSED) {
            // Still try unlinking stale socket if not actively refused? Only unlink on ECONNREFUSED.
            warn("LiveIPC: socket exists (errno=", errNo, "), attempting unlink: ", path);
        }
    }

    if (unlink(cPath) != 0) {
        err("LiveIPC: failed to remove stale socket ", path);
        return false;
    }
    return true;
}

private void sendAndCloseClient(int fd, scope const(char)[] payload) nothrow @nogc @trusted {
    if (fd < 0)
        return;
    size_t sent = 0;
    while (sent < payload.length) {
        immutable ssize_t n = send(fd, payload.ptr + sent, payload.length - sent, MSG_NOSIGNAL);
        if (n <= 0)
            break;
        sent += cast(size_t) n;
    }
    .close(fd);
}
