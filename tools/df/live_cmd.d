/// Live process IPC client (`df live`) over a local `AF_UNIX` domain socket.
///
/// Zero MCP overhead, zero SDL/WGPU dependencies; communicates with a running
/// `--ipc[=<path>]` dev game process via single-line KDL requests and responses.
module tools.df.live_cmd;

import std.algorithm : startsWith;
import std.array : appender;
import std.conv : to;
import std.format : format, formattedWrite;
import std.path : absolutePath, buildNormalizedPath;
import std.stdio : stderr, writeln;
import std.string : indexOf, strip;

import engine.scene.kdl : KdlDocument, KdlParseException, parseKdl;

@safe:

enum string DEFAULT_LIVE_SOCK = "/tmp/dawnforge.sock";

struct LiveClientRequest {
    string sockPath = DEFAULT_LIVE_SOCK;
    int timeoutMs = 30_000;
    string wireLine;
    bool showHelp = false;
    string error;
}

/// Parse `df live ...` CLI arguments into a single-line KDL wire request.
LiveClientRequest buildLiveWireRequest(const(string)[] args) @safe {
    LiveClientRequest req;
    string[] positional;

    foreach (a; args) {
        if (a == "help" || a == "-h" || a == "--help") {
            req.showHelp = true;
            return req;
        }
        if (a.startsWith("--sock=")) {
            req.sockPath = a["--sock=".length .. $];
            if (req.sockPath.length == 0) {
                req.error = "empty --sock= path";
                return req;
            }
        } else if (a.startsWith("--timeout=")) {
            try {
                req.timeoutMs = a["--timeout=".length .. $].to!int();
                if (req.timeoutMs <= 0) {
                    req.error = "--timeout= must be > 0";
                    return req;
                }
            } catch (Exception) {
                req.error = "invalid --timeout= value";
                return req;
            }
        } else {
            positional ~= a;
        }
    }

    if (positional.length == 0) {
        req.showHelp = true;
        return req;
    }

    immutable sub = positional[0];
    const(string)[] rest = positional[1 .. $];

    switch (sub) {
        case "inspect":
            bool kdl = false;
            foreach (a; rest) {
                if (a == "--kdl") kdl = true;
                else { req.error = "unknown flag for inspect: `" ~ a ~ "`"; return req; }
            }
            req.wireLine = kdl ? "inspect format=kdl" : "inspect";
            return req;

        case "shot":
            string outPath;
            uint w = 512;
            uint h = 288;
            foreach (a; rest) {
                if (a.startsWith("--size=")) {
                    if (!parseShotSize(a["--size=".length .. $], w, h)) {
                        req.error = "invalid --size= (expected WxH)";
                        return req;
                    }
                } else if (a.startsWith("-")) {
                    req.error = "unknown flag for shot: `" ~ a ~ "`";
                    return req;
                } else if (outPath.length == 0) {
                    outPath = a;
                } else {
                    req.error = "unexpected argument for shot: `" ~ a ~ "`";
                    return req;
                }
            }
            if (outPath.length == 0) {
                req.error = "shot requires <out.png>";
                return req;
            }
            immutable absOut = () @trusted { return buildNormalizedPath(absolutePath(outPath)); }();
            req.wireLine = format(`shot "%s" width=%s height=%s`, kdlEscape(absOut), w, h);
            return req;

        case "profile":
            uint frames = 60;
            foreach (a; rest) {
                string numStr = a;
                if (a.startsWith("--frames="))
                    numStr = a["--frames=".length .. $];
                else if (a.startsWith("frames="))
                    numStr = a["frames=".length .. $];
                else if (a.startsWith("-")) {
                    req.error = "unknown flag for profile: `" ~ a ~ "`";
                    return req;
                }
                try {
                    frames = numStr.to!uint();
                    if (frames == 0) {
                        req.error = "profile frames must be >= 1";
                        return req;
                    }
                } catch (Exception) {
                    req.error = "invalid profile frame count: `" ~ a ~ "`";
                    return req;
                }
            }
            req.wireLine = format("profile frames=%s", frames);
            return req;

        case "pause":
            if (rest.length > 0) {
                req.error = "pause takes no arguments";
                return req;
            }
            req.wireLine = "pause";
            return req;

        case "resume":
            if (rest.length > 0) {
                req.error = "resume takes no arguments";
                return req;
            }
            req.wireLine = "resume";
            return req;

        case "step":
            uint n = 1;
            if (rest.length > 1) {
                req.error = "step takes at most 1 argument [N]";
                return req;
            }
            if (rest.length == 1) {
                try {
                    n = rest[0].to!uint();
                    if (n == 0) {
                        req.error = "step count must be >= 1";
                        return req;
                    }
                } catch (Exception) {
                    req.error = "invalid step count: `" ~ rest[0] ~ "`";
                    return req;
                }
            }
            req.wireLine = format("step %s", n);
            return req;

        case "set":
            if (rest.length == 2) {
                req.wireLine = format(`set "%s" "%s"`, kdlEscape(rest[0]), kdlEscape(rest[1]));
                return req;
            }
            if (rest.length == 3) {
                req.wireLine = format(`set "%s" "%s" "%s"`,
                    kdlEscape(rest[0]), kdlEscape(rest[1]), kdlEscape(rest[2]));
                return req;
            }
            req.error = "set requires <entity> <component.field> <value> (or <tunable> <value>)";
            return req;

        case "quit":
            if (rest.length > 0) {
                req.error = "quit takes no arguments";
                return req;
            }
            req.wireLine = "quit";
            return req;

        default:
            req.error = "unknown live subcommand `" ~ sub ~ "` (run `df live --help`)";
            return req;
    }
}

/// Entry point for `df live ...`. Returns exit code (`0` ok, `1` runtime/IPC error, `2` CLI error).
int runLiveCommand(const(string)[] args) @trusted {
    auto req = buildLiveWireRequest(args);
    if (req.showHelp) {
        printLiveHelp();
        return 0;
    }
    if (req.error.length > 0) {
        stderr.writeln("df live: ", req.error);
        return 2;
    }

    version (Posix) {
        string rawResp;
        string connErr;
        if (!sendUnixSocketRequest(req.sockPath, req.wireLine, req.timeoutMs, rawResp, connErr)) {
            stderr.writeln("df live: ", connErr);
            return 1;
        }

        string textOut;
        string errMsg;
        immutable bool ok = decodeLiveResponse(rawResp, textOut, errMsg);
        if (!ok) {
            stderr.writeln("df live: ", errMsg);
            return 1;
        }
        if (textOut.length > 0)
            writeln(textOut);
        return 0;
    } else {
        stderr.writeln("df live: AF_UNIX IPC is only supported on POSIX");
        return 2;
    }
}

bool decodeLiveResponse(string rawResp, out string textOut, out string errMsg) @safe {
    immutable trimmed = rawResp.strip();
    if (trimmed.length == 0) {
        errMsg = "empty response from game process";
        return false;
    }

    KdlDocument doc;
    try {
        doc = parseKdl(trimmed);
    } catch (KdlParseException e) {
        errMsg = "malformed KDL response: " ~ e.msg;
        return false;
    }
    if (doc.nodes.length == 0) {
        errMsg = "empty KDL response";
        return false;
    }

    const node = &doc.nodes[0];
    if (node.name == "ok") {
        foreach (ref const p; node.props) {
            if (p.key == "text") {
                textOut = p.value.strVal;
                return true;
            }
        }
        return true;
    }

    foreach (ref const p; node.props) {
        if (p.key == "msg") {
            errMsg = p.value.strVal;
            return false;
        }
    }
    errMsg = "remote command failed";
    return false;
}

version (Posix) {
    private bool sendUnixSocketRequest(
        string sockPath,
        string wireLine,
        int timeoutMs,
        out string response,
        out string errMsg
    ) @trusted {
        import core.stdc.errno : errno;
        import core.sys.posix.poll : poll, pollfd, POLLIN;
        import core.sys.posix.sys.socket :
            AF_UNIX, connect, recv, send, sockaddr, SOCK_STREAM, socket, socklen_t;
        import core.sys.posix.sys.types : ssize_t;
        import core.sys.posix.sys.un : sockaddr_un;
        import core.sys.posix.unistd : close;

        if (sockPath.length >= 108) {
            errMsg = "socket path too long (max 107 bytes): " ~ sockPath;
            return false;
        }

        immutable int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            errMsg = "failed to create AF_UNIX socket";
            return false;
        }
        scope (exit) close(fd);

        sockaddr_un addr;
        addr.sun_family = AF_UNIX;
        addr.sun_path[] = 0;
        foreach (i, c; sockPath)
            addr.sun_path[i] = cast(byte) c;

        if (connect(fd, cast(const(sockaddr)*) &addr, cast(socklen_t) sockaddr_un.sizeof) != 0) {
            errMsg = format("cannot connect to %s (errno=%s) — start game with --ipc=%s",
                sockPath, errno, sockPath);
            return false;
        }

        immutable payload = wireLine ~ "\n";
        size_t sent = 0;
        while (sent < payload.length) {
            immutable ssize_t n = send(fd, payload.ptr + sent, payload.length - sent, 0);
            if (n <= 0) {
                errMsg = "failed to write request to socket";
                return false;
            }
            sent += cast(size_t) n;
        }

        auto buf = appender!string();
        char[4096] chunk = 0;
        while (true) {
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            immutable int pr = poll(&pfd, 1, timeoutMs);
            if (pr == 0) {
                errMsg = format("timed out waiting for response after %sms", timeoutMs);
                return false;
            }
            if (pr < 0) {
                errMsg = "poll() failed while waiting for response";
                return false;
            }

            immutable ssize_t rn = recv(fd, chunk.ptr, chunk.length, 0);
            if (rn < 0) {
                errMsg = "recv() failed";
                return false;
            }
            if (rn == 0)
                break;

            buf.put(chunk[0 .. cast(size_t) rn]);
            if (chunk[cast(size_t) rn - 1] == '\n')
                break;
        }

        response = buf.data;
        return true;
    }
}

private bool parseShotSize(string s, out uint w, out uint h) pure @safe {
    immutable sep = s.indexOf('x');
    if (sep <= 0 || sep + 1 >= s.length) return false;
    try {
        w = s[0 .. sep].to!uint();
        h = s[sep + 1 .. $].to!uint();
        return w > 0 && h > 0;
    } catch (Exception) {
        return false;
    }
}

private string kdlEscape(scope const(char)[] s) pure @safe {
    auto buf = appender!string();
    foreach (char c; s) {
        switch (c) {
            case '"':  buf.put(`\"`); break;
            case '\\': buf.put(`\\`); break;
            case '\n': buf.put(`\n`); break;
            case '\r': buf.put(`\r`); break;
            case '\t': buf.put(`\t`); break;
            default:   buf.put(c); break;
        }
    }
    return buf.data;
}

private void printLiveHelp() @safe {
    writeln(
`df live — optional live process IPC over local AF_UNIX socket

Usage:
  df live [--sock=/tmp/dawnforge.sock] <command>

Commands:
  inspect [--kdl]                  Return WorldOracle report for current frame
  shot <out.png> [--size=512x288]  Capture next rendered frame to PNG
  profile [frames=60]              Collect CPU/GPU profiler zones + wgpu stats
  pause                            Pause fixed-step simulation
  resume                           Resume fixed-step simulation
  step [N=1]                       Advance exactly N fixed simulation steps
  set <entity> <comp.field> <val>  Update reflected component field (or tunable)
  quit                             Ask the running game process to exit cleanly`
    );
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("live_cmd: buildLiveWireRequest and decodeLiveResponse")
@safe unittest {
    assert(buildLiveWireRequest(["help"]).showHelp);
    assert(buildLiveWireRequest(["--help"]).showHelp);

    auto r1 = buildLiveWireRequest(["--sock=/tmp/a.sock", "step", "10"]);
    assert(r1.error.length == 0);
    assert(r1.sockPath == "/tmp/a.sock");
    assert(r1.wireLine == "step 10");

    auto r2 = buildLiveWireRequest(["inspect", "--kdl", "--sock=/tmp/b.sock"]);
    assert(r2.error.length == 0);
    assert(r2.sockPath == "/tmp/b.sock");
    assert(r2.wireLine == "inspect format=kdl");

    auto r3 = buildLiveWireRequest(["set", "sun", "Light.intensity", "3.5"]);
    assert(r3.error.length == 0);
    assert(r3.wireLine == `set "sun" "Light.intensity" "3.5"`);

    auto r4 = buildLiveWireRequest(["profile", "30"]);
    assert(r4.error.length == 0);
    assert(r4.wireLine == "profile frames=30");

    auto rBad = buildLiveWireRequest(["step", "0"]);
    assert(rBad.error.length > 0);

    string txt, err;
    assert(decodeLiveResponse("ok frame=10 text=\"hello\\nworld\"\n", txt, err));
    assert(txt == "hello\nworld");

    assert(!decodeLiveResponse(`err msg="bad field"`, txt, err));
    assert(err == "bad field");
}
