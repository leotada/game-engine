/// Integration-style unit tests for `engine.devtools.live_ipc`.
module engine.devtools.live_ipc_tests;

@safe:

version (Posix) {
    version (NoLiveIpc) {
        private enum bool LIVE_IPC_TESTS = false;
    } else version (StaticSDLDeps) {
        private enum bool LIVE_IPC_TESTS = false;
    } else version (DawnforgeLiveIpc) {
        private enum bool LIVE_IPC_TESTS = true;
    } else debug {
        private enum bool LIVE_IPC_TESTS = true;
    } else {
        private enum bool LIVE_IPC_TESTS = false;
    }
} else {
    private enum bool LIVE_IPC_TESTS = false;
}

static if (LIVE_IPC_TESTS):

version (unittest) {
    private string testIpcRoundtrip(string sockPath, string requestLine) @trusted {
        import core.sys.posix.sys.socket :
            AF_UNIX, connect, recv, send, sockaddr, SOCK_STREAM, socket, socklen_t;
        import core.sys.posix.sys.types : ssize_t;
        import core.sys.posix.sys.un : sockaddr_un;
        import core.sys.posix.unistd : close;

        immutable int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        assert(fd >= 0);
        scope (exit) close(fd);

        sockaddr_un addr;
        addr.sun_family = AF_UNIX;
        addr.sun_path[] = 0;
        foreach (i, c; sockPath)
            addr.sun_path[i] = cast(byte) c;

        immutable int rc = connect(fd, cast(const(sockaddr)*) &addr, cast(socklen_t) sockaddr_un.sizeof);
        assert(rc == 0);

        immutable msg = requestLine ~ "\n";
        immutable ssize_t wn = send(fd, msg.ptr, msg.length, 0);
        assert(wn == cast(ssize_t) msg.length);

        char[8192] buf = 0;
        size_t total = 0;
        while (total < buf.length) {
            immutable ssize_t rn = recv(fd, buf.ptr + total, buf.length - total, 0);
            if (rn <= 0) break;
            total += cast(size_t) rn;
            if (buf[total - 1] == '\n') break;
        }
        return buf[0 .. total].idup;
    }
}

@("live_ipc: AF_UNIX 0600 permissions, pause/step/resume/inspect/set/profile/quit, and unlink")
@safe unittest {
    import core.sys.posix.sys.stat : lstat, stat_t;
    import core.sys.posix.unistd : getpid;
    import std.algorithm.searching : canFind;
    import std.file : exists;
    import std.format : format;
    import engine.runtime.builder : worldBuilder;
    import engine.runtime.game_app : GameApp, GameConfig;
    import engine.scene.graph : Transform;
    import engine.scene.kdl : parseKdl;
    import engine.scene.light : Light;

    immutable string sock = () @trusted {
        return format("/tmp/dawnforge-live-test-%s.sock", getpid());
    }();

    {
        GameConfig cfg;
        cfg.headless = true;
        cfg.enableGpu = false;
        cfg.enablePhysics = true;
        cfg.ipcPath = sock;

        auto game = GameApp.create(cfg);
        scope (exit) game.destroy();

        assert(game.hasLiveIpc());
        assert(exists(sock));

        () @trusted {
            stat_t st;
            auto cSock = (sock ~ "\0").ptr;
            assert(lstat(cSock, &st) == 0);
            assert((st.st_mode & 0b111_111_111) == 0b110_000_000);
        }();

        auto b = worldBuilder(game.world, true);
        b.spawnCamera("cam").at(0, 3, 8).lookAt(0, 0, 0).current();
        immutable sunId = b.spawnDirLight("sun").at(0, 6, 0).id();
        b.spawn("Floor").at(0, -0.5f, 0).cube(12, 1, 12).staticBox();
        immutable boxId = b.spawn("Box").at(0, 3.0f, 0).cube(1, 1, 1).dynamicBox().id();
        game.syncPhysics();

        string sendAndPump(string cmd) {
            import core.atomic : atomicLoad, atomicStore;
            import core.thread : Thread;
            import core.time : MonoTime, msecs;

            string reply;
            shared bool done = false;
            auto t = () @trusted {
                auto thr = new Thread({
                    scope (exit) atomicStore(done, true);
                    reply = testIpcRoundtrip(sock, cmd);
                });
                thr.start();
                return thr;
            }();
            immutable deadline = MonoTime.currTime + 5000.msecs;
            while (!atomicLoad(done) && MonoTime.currTime < deadline) {
                game.stepFrame(1.0f / 60.0f);
                () @trusted { Thread.sleep(1.msecs); }();
            }
            () @trusted { t.join(); }();
            return reply;
        }

        auto rPause = parseKdl(sendAndPump("pause"));
        assert(rPause.nodes[0].name == "ok");
        assert(game.simPaused);

        immutable uint frameBeforeStep = game.frameCounter;
        immutable float yBefore = game.world.get!Transform(boxId).position.y;
        auto rStep = parseKdl(sendAndPump("step 10"));
        assert(rStep.nodes[0].name == "ok");
        assert(game.frameCounter == frameBeforeStep + 10);
        assert(game.world.get!Transform(boxId).position.y < yBefore);

        auto rInspect = parseKdl(sendAndPump("inspect format=kdl"));
        assert(rInspect.nodes[0].name == "ok");
        string inspectText;
        foreach (ref const p; rInspect.nodes[0].props)
            if (p.key == "text") inspectText = p.value.strVal;
        assert(inspectText.canFind("Box"));

        auto rSetLight = parseKdl(sendAndPump(`set "sun" "Light.intensity" "4.5"`));
        assert(rSetLight.nodes[0].name == "ok");
        assert(game.world.get!Light(sunId).intensity == 4.5f);

        auto rSetTunable = parseKdl(sendAndPump(`set "tunable" "player.speed" "12.5"`));
        assert(rSetTunable.nodes[0].name == "ok");
        assert(game.tunables.getFloat("player.speed") == 12.5f);

        auto rSetErr = parseKdl(sendAndPump(`set "sun" "Light.intensity" "-5"`));
        assert(rSetErr.nodes[0].name == "err");

        auto rProfile = parseKdl(sendAndPump("profile 3"));
        assert(rProfile.nodes[0].name == "ok");

        auto rResume = parseKdl(sendAndPump("resume"));
        assert(rResume.nodes[0].name == "ok");
        assert(!game.simPaused);

        auto rQuit = parseKdl(sendAndPump("quit"));
        assert(rQuit.nodes[0].name == "ok");
        assert(!game.running());
    }

    assert(!exists(sock));
}
