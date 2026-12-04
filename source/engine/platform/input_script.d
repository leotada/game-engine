/// Deterministic `.inputs` script parser, `@nogc` player, and recorder.
///
/// Format (1 event per line, `#` comments):
/// ```text
/// # frame  command      args
/// 0        key_down     w
/// 30       key_press    space      # down on frame 30, automatic up on frame 31
/// 45       mouse_delta  120 -15
/// 60       key_up       w
/// 90       mouse_down   left
/// 95       mouse_up     left
/// ```
module engine.platform.input_script;

import std.algorithm : sort;
import std.ascii : isWhite, toLower;
import std.conv : to;
import std.file : readText, write;
import std.format : format; // lint:allow(no-format-in-hotpath): load/save-time .inputs script parser & writer (playback is @nogc)
import std.string : indexOf, splitLines, strip;

import engine.core.pod : isPod;
import engine.core.podbuf : PodBuffer;
import engine.platform.input : InputState, Key, MouseButton;

@safe:

enum InputScriptCmd : ubyte {
    keyDown,
    keyUp,
    mouseMove,
    mouseDelta,
    mouseDown,
    mouseUp,
    wheel,
}

struct InputScriptEvent {
    uint frame = 0;
    uint seq = 0; /// stable tie-breaker for events on the same frame
    InputScriptCmd cmd = InputScriptCmd.keyDown;
    Key key = Key.unknown;
    MouseButton button = MouseButton.left;
    float a = 0.0f;
    float b = 0.0f;
    float c = 0.0f;
    float d = 0.0f;
}
static assert(isPod!InputScriptEvent);

/// POD container of parsed `.inputs` events, sorted stably by `frame`.
struct InputScript {
    PodBuffer!InputScriptEvent events;

    @disable this(this);

    ~this() nothrow @nogc {
        events.release();
    }

    void clear() nothrow @nogc {
        events.clear();
    }

    size_t length() const nothrow @nogc {
        return events.length;
    }

    const(InputScriptEvent)[] opSlice() const return nothrow @nogc {
        return events[];
    }
}

/// POD parse status returned by `parseInputScript` / `loadInputScript`.
struct InputScriptStatus {
    bool ok = false;
    uint errorLine = 0;
    private char[256] _msgBuf = 0;
    private uint _msgLen = 0;

    const(char)[] message() const return nothrow @nogc {
        return _msgBuf[0 .. _msgLen];
    }

    private void setError(uint line, scope const(char)[] msg) nothrow @nogc {
        ok = false;
        errorLine = line;
        immutable n = msg.length < _msgBuf.length ? msg.length : _msgBuf.length;
        if (n > 0)
            _msgBuf[0 .. n] = msg[0 .. n];
        _msgLen = cast(uint) n;
    }
}
static assert(isPod!InputScriptStatus);

/// Lookup a `Key` member by name via compile-time reflection (`__traits(allMembers, Key)`).
bool parseKeyName(scope const(char)[] raw, out Key key) pure nothrow @nogc {
    if (raw.length == 0) return false;
    // Strip optional trailing '_' when comparing friendly names like `return` or `delete`.
    static bool eqNoCase(scope const(char)[] a, scope const(char)[] b) pure nothrow @nogc {
        if (a.length != b.length) return false;
        foreach (i; 0 .. a.length) {
            if (toLower(a[i]) != toLower(b[i])) return false;
        }
        return true;
    }

    static foreach (member; __traits(allMembers, Key)) {{
        enum string mName = member;
        enum string cleanName = mName[$ - 1] == '_' ? mName[0 .. $ - 1] : mName;
        if (eqNoCase(raw, mName) || (cleanName.length != mName.length && eqNoCase(raw, cleanName))) {
            key = __traits(getMember, Key, member);
            return true;
        }
    }}
    return false;
}

/// Return the canonical lowercase name of `Key` via compile-time reflection.
const(char)[] keyToName(Key k) pure nothrow @nogc {
    static foreach (member; __traits(allMembers, Key)) {{
        if (k == __traits(getMember, Key, member)) {
            enum string mName = member;
            static if (mName[$ - 1] == '_')
                return mName[0 .. $ - 1];
            else
                return mName;
        }
    }}
    return "unknown";
}

/// Lookup a `MouseButton` member by name via compile-time reflection.
bool parseMouseButtonName(scope const(char)[] raw, out MouseButton btn) pure nothrow @nogc {
    if (raw.length == 0) return false;
    static bool eqNoCase(scope const(char)[] a, scope const(char)[] b) pure nothrow @nogc {
        if (a.length != b.length) return false;
        foreach (i; 0 .. a.length) {
            if (toLower(a[i]) != toLower(b[i])) return false;
        }
        return true;
    }

    static foreach (member; __traits(allMembers, MouseButton)) {
        if (eqNoCase(raw, member)) {
            btn = __traits(getMember, MouseButton, member);
            return true;
        }
    }
    return false;
}

/// Return the canonical name of `MouseButton`.
const(char)[] mouseButtonToName(MouseButton b) pure nothrow @nogc {
    static foreach (member; __traits(allMembers, MouseButton)) {
        if (b == __traits(getMember, MouseButton, member)) {
            return member;
        }
    }
    return "left";
}

/// Parse `.inputs` text into `script`, sorting events stably by `frame`.
InputScriptStatus parseInputScript(scope const(char)[] text, out InputScript script) @trusted {
    InputScriptStatus st;
    st.ok = true;

    uint seq = 0;
    foreach (idx, rawLine; text.splitLines()) {
        immutable uint lineNo = cast(uint)(idx + 1);
        const(char)[] line = rawLine;
        immutable hashPos = line.indexOf('#');
        if (hashPos >= 0) {
            line = line[0 .. hashPos];
        }
        line = line.strip();
        if (line.length == 0) continue;

        string[6] tok;
        size_t nTok = splitTokens(line, tok[]);
        if (nTok < 2) {
            st.setError(lineNo, "expected `<frame> <command> [args...]`");
            script.clear();
            return st;
        }

        uint frame = 0;
        try {
            frame = tok[0].to!uint();
        } catch (Exception) {
            st.setError(lineNo, format("invalid frame index `%s`", tok[0]));
            script.clear();
            return st;
        }

        immutable cmd = tok[1];
        if (cmd == "key_down" || cmd == "key_up" || cmd == "key_press") {
            if (nTok != 3) {
                st.setError(lineNo, format("`%s` expects 1 key argument", cmd));
                script.clear();
                return st;
            }
            Key k;
            if (!parseKeyName(tok[2], k)) {
                st.setError(lineNo, format("unknown key `%s`", tok[2]));
                script.clear();
                return st;
            }
            if (cmd == "key_down") {
                script.events.put(InputScriptEvent(frame, seq++, InputScriptCmd.keyDown, k));
            } else if (cmd == "key_up") {
                script.events.put(InputScriptEvent(frame, seq++, InputScriptCmd.keyUp, k));
            } else {
                script.events.put(InputScriptEvent(frame, seq++, InputScriptCmd.keyDown, k));
                script.events.put(InputScriptEvent(frame + 1, seq++, InputScriptCmd.keyUp, k));
            }
        } else if (cmd == "mouse_delta" || cmd == "wheel") {
            if (nTok != 4) {
                st.setError(lineNo, format("`%s` expects `<dx> <dy>`", cmd));
                script.clear();
                return st;
            }
            float dx = 0, dy = 0;
            try {
                dx = tok[2].to!float();
                dy = tok[3].to!float();
            } catch (Exception) {
                st.setError(lineNo, format("invalid float arguments for `%s`", cmd));
                script.clear();
                return st;
            }
            immutable c = cmd == "mouse_delta" ? InputScriptCmd.mouseDelta : InputScriptCmd.wheel;
            InputScriptEvent ev;
            ev.frame = frame;
            ev.seq = seq++;
            ev.cmd = c;
            ev.a = dx;
            ev.b = dy;
            script.events.put(ev);
        } else if (cmd == "mouse_move") {
            if (nTok != 4 && nTok != 6) {
                st.setError(lineNo, "`mouse_move` expects `<x> <y> [<dx> <dy>]`");
                script.clear();
                return st;
            }
            float x = 0, y = 0, dx = 0, dy = 0;
            try {
                x = tok[2].to!float();
                y = tok[3].to!float();
                if (nTok == 6) {
                    dx = tok[4].to!float();
                    dy = tok[5].to!float();
                }
            } catch (Exception) {
                st.setError(lineNo, "invalid float arguments for `mouse_move`");
                script.clear();
                return st;
            }
            InputScriptEvent ev;
            ev.frame = frame;
            ev.seq = seq++;
            ev.cmd = InputScriptCmd.mouseMove;
            ev.a = x;
            ev.b = y;
            ev.c = dx;
            ev.d = dy;
            script.events.put(ev);
        } else if (cmd == "mouse_down" || cmd == "mouse_up" || cmd == "mouse_click") {
            if (nTok != 3) {
                st.setError(lineNo, format("`%s` expects 1 button argument", cmd));
                script.clear();
                return st;
            }
            MouseButton btn;
            if (!parseMouseButtonName(tok[2], btn)) {
                st.setError(lineNo, format("unknown mouse button `%s`", tok[2]));
                script.clear();
                return st;
            }
            if (cmd == "mouse_down") {
                InputScriptEvent ev;
                ev.frame = frame;
                ev.seq = seq++;
                ev.cmd = InputScriptCmd.mouseDown;
                ev.button = btn;
                script.events.put(ev);
            } else if (cmd == "mouse_up") {
                InputScriptEvent ev;
                ev.frame = frame;
                ev.seq = seq++;
                ev.cmd = InputScriptCmd.mouseUp;
                ev.button = btn;
                script.events.put(ev);
            } else {
                InputScriptEvent dn;
                dn.frame = frame;
                dn.seq = seq++;
                dn.cmd = InputScriptCmd.mouseDown;
                dn.button = btn;
                script.events.put(dn);
                InputScriptEvent up;
                up.frame = frame + 1;
                up.seq = seq++;
                up.cmd = InputScriptCmd.mouseUp;
                up.button = btn;
                script.events.put(up);
            }
        } else {
            st.setError(lineNo, format("unknown command `%s`", cmd));
            script.clear();
            return st;
        }
    }

    if (script.events.length > 1) {
        script.events[].sort!((ref const a, ref const b) =>
            a.frame < b.frame || (a.frame == b.frame && a.seq < b.seq));
    }
    return st;
}

/// Load and parse a `.inputs` file from disk.
InputScriptStatus loadInputScript(string path, out InputScript script) @trusted {
    InputScriptStatus st;
    string text;
    try {
        text = readText(path);
    } catch (Exception e) {
        st.setError(1, e.msg);
        return st;
    }
    return parseInputScript(text, script);
}

/// `@nogc` frame-by-frame playback driver for an `InputScript`.
struct InputPlayer {
    private const(InputScript)* _script = null;
    private size_t _cursor = 0;

    void attach(const(InputScript)* script) nothrow @nogc {
        _script = script;
        _cursor = 0;
    }

    void reset() nothrow @nogc {
        _cursor = 0;
    }

    bool done() const nothrow @nogc {
        return _script is null || _cursor >= _script.events.length;
    }

    /// Inject all events scheduled for `frameIndex` (or earlier unconsumed frames) into `input`.
    void applyFrame(uint frameIndex, ref InputState input) nothrow @nogc {
        if (_script is null) return;
        applyFrame(frameIndex, input, *_script);
    }

    /// DIP1000-friendly `@safe` overload that avoids storing a stack pointer.
    void applyFrame(uint frameIndex, ref InputState input, ref const InputScript script) nothrow @nogc {
        const evs = script.events[];
        while (_cursor < evs.length && evs[_cursor].frame <= frameIndex) {
            const ev = evs[_cursor++];
            final switch (ev.cmd) {
                case InputScriptCmd.keyDown:
                    input.injectKeyDown(ev.key);
                    break;
                case InputScriptCmd.keyUp:
                    input.injectKeyUp(ev.key);
                    break;
                case InputScriptCmd.mouseMove:
                    input.injectMouseMove(ev.a, ev.b, ev.c, ev.d);
                    break;
                case InputScriptCmd.mouseDelta:
                    input.injectMouseDelta(ev.a, ev.b);
                    break;
                case InputScriptCmd.mouseDown:
                    input.injectMouseButton(ev.button, true);
                    break;
                case InputScriptCmd.mouseUp:
                    input.injectMouseButton(ev.button, false);
                    break;
                case InputScriptCmd.wheel:
                    input.injectWheel(ev.a, ev.b);
                    break;
            }
        }
    }
}

/// `@nogc` per-frame recorder capturing `InputState` edges/deltas into `.inputs` format.
struct InputRecorder {
    PodBuffer!InputScriptEvent events;
    private uint _seq = 0;

    @disable this(this);

    ~this() nothrow @nogc {
        events.release();
    }

    void clear() nothrow @nogc {
        events.clear();
        _seq = 0;
    }

    /// Record all key/mouse/wheel events observed on `frameIndex`.
    void recordFrame(uint frameIndex, ref const InputState input) nothrow @nogc {
        static foreach (member; __traits(allMembers, Key)) {{
            enum Key k = __traits(getMember, Key, member);
            static if (k != Key.unknown) {
                if (input.keyPressed(k)) {
                    events.put(InputScriptEvent(frameIndex, _seq++, InputScriptCmd.keyDown, k));
                }
                if (input.keyUp(k)) {
                    events.put(InputScriptEvent(frameIndex, _seq++, InputScriptCmd.keyUp, k));
                }
            }
        }}
        static foreach (member; __traits(allMembers, MouseButton)) {{
            enum MouseButton btn = __traits(getMember, MouseButton, member);
            if (input.mousePressed(btn)) {
                InputScriptEvent ev;
                ev.frame = frameIndex;
                ev.seq = _seq++;
                ev.cmd = InputScriptCmd.mouseDown;
                ev.button = btn;
                events.put(ev);
            }
            if (input.mouseUp(btn)) {
                InputScriptEvent ev;
                ev.frame = frameIndex;
                ev.seq = _seq++;
                ev.cmd = InputScriptCmd.mouseUp;
                ev.button = btn;
                events.put(ev);
            }
        }}
        if (input.mdx() != 0.0f || input.mdy() != 0.0f) {
            InputScriptEvent ev;
            ev.frame = frameIndex;
            ev.seq = _seq++;
            ev.cmd = InputScriptCmd.mouseDelta;
            ev.a = input.mdx();
            ev.b = input.mdy();
            events.put(ev);
        }
        if (input.wheelX() != 0.0f || input.wheelY() != 0.0f) {
            InputScriptEvent ev;
            ev.frame = frameIndex;
            ev.seq = _seq++;
            ev.cmd = InputScriptCmd.wheel;
            ev.a = input.wheelX();
            ev.b = input.wheelY();
            events.put(ev);
        }
    }

    /// Format recorded events as a `.inputs` text script.
    string formatScript() const @trusted {
        import std.array : appender;
        auto buf = appender!string();
        buf.put("# frame  command      args\n");
        foreach (ref const ev; events[]) {
            final switch (ev.cmd) {
                case InputScriptCmd.keyDown:
                    buf.put(format("%u\tkey_down\t%s\n", ev.frame, keyToName(ev.key)));
                    break;
                case InputScriptCmd.keyUp:
                    buf.put(format("%u\tkey_up\t%s\n", ev.frame, keyToName(ev.key)));
                    break;
                case InputScriptCmd.mouseMove:
                    buf.put(format("%u\tmouse_move\t%.3f %.3f %.3f %.3f\n", ev.frame, ev.a, ev.b, ev.c, ev.d));
                    break;
                case InputScriptCmd.mouseDelta:
                    buf.put(format("%u\tmouse_delta\t%.3f %.3f\n", ev.frame, ev.a, ev.b));
                    break;
                case InputScriptCmd.mouseDown:
                    buf.put(format("%u\tmouse_down\t%s\n", ev.frame, mouseButtonToName(ev.button)));
                    break;
                case InputScriptCmd.mouseUp:
                    buf.put(format("%u\tmouse_up\t%s\n", ev.frame, mouseButtonToName(ev.button)));
                    break;
                case InputScriptCmd.wheel:
                    buf.put(format("%u\twheel\t%.3f %.3f\n", ev.frame, ev.a, ev.b));
                    break;
            }
        }
        return buf.data;
    }

    void saveToFile(string path) const @trusted {
        write(path, formatScript());
    }
}

private size_t splitTokens(scope const(char)[] line, string[] outToks) @safe {
    size_t count = 0;
    size_t i = 0;
    while (i < line.length && count < outToks.length) {
        while (i < line.length && isWhite(line[i])) i++;
        if (i >= line.length) break;
        immutable start = i;
        while (i < line.length && !isWhite(line[i])) i++;
        outToks[count++] = line[start .. i].idup;
    }
    return count;
}

@("input_script: parse, key_press expansion, @nogc playback, and recorder round-trip")
@safe unittest {
    immutable src =
        "# sample input script\n" ~
        "0   key_down    w\n" ~
        "2   key_press   space   # down frame 2, up frame 3\n" ~
        "2   mouse_delta 12.5 -4.0\n" ~
        "4   key_up      w\n" ~
        "5   mouse_down  left\n" ~
        "6   mouse_up    left\n";

    InputScript script;
    auto st = parseInputScript(src, script);
    assert(st.ok);
    assert(script.length == 7);

    InputState input;
    InputPlayer player;

    InputRecorder rec;

    // Frame 0: w down
    input.beginFrame();
    player.applyFrame(0, input, script);
    rec.recordFrame(0, input);
    assert(input.keyPressed(Key.w) && input.keyDown(Key.w));

    // Frame 1: w held
    input.beginFrame();
    player.applyFrame(1, input, script);
    rec.recordFrame(1, input);
    assert(!input.keyPressed(Key.w) && input.keyDown(Key.w));

    // Frame 2: space pressed + mouse_delta
    input.beginFrame();
    player.applyFrame(2, input, script);
    rec.recordFrame(2, input);
    assert(input.keyPressed(Key.space) && input.keyDown(Key.space));
    assert(input.mdx() == 12.5f && input.mdy() == -4.0f);

    // Frame 3: space auto-released
    input.beginFrame();
    player.applyFrame(3, input, script);
    rec.recordFrame(3, input);
    assert(input.keyUp(Key.space) && !input.keyDown(Key.space));

    // Frame 4: w released
    input.beginFrame();
    player.applyFrame(4, input, script);
    rec.recordFrame(4, input);
    assert(input.keyUp(Key.w) && !input.keyDown(Key.w));

    // Frame 5-6: mouse left down then up
    input.beginFrame();
    player.applyFrame(5, input, script);
    rec.recordFrame(5, input);
    assert(input.mousePressed(MouseButton.left) && input.mouseDown(MouseButton.left));

    input.beginFrame();
    player.applyFrame(6, input, script);
    rec.recordFrame(6, input);
    assert(input.mouseUp(MouseButton.left) && !input.mouseDown(MouseButton.left));

    // Round-trip recorded script
    InputScript reParsed;
    auto st2 = parseInputScript(rec.formatScript(), reParsed);
    assert(st2.ok);
    assert(reParsed.length == script.length);

    // Invalid key returns error line
    InputScript bad;
    auto badSt = parseInputScript("0 key_down not_a_real_key\n", bad);
    assert(!badSt.ok && badSt.errorLine == 1);
}
