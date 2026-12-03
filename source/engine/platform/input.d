/// Per-frame keyboard, mouse & gamepad input tracking built on SDL3 events.
module engine.platform.input;

import bindings.sdl3;
import engine.math.vec : Vec2;
import engine.platform.gamepad;
import engine.platform.input_map : InputMap;
import core.stdc.stdio : fprintf, stderr;

@safe:

/// Keyboard key identifiers.
enum Key : uint {
    unknown  = 0,
    escape   = SDL_Scancode.SCANCODE_ESCAPE,
    space    = SDL_Scancode.SCANCODE_SPACE,
    tab      = SDL_Scancode.SCANCODE_TAB,
    lshift   = SDL_Scancode.SCANCODE_LSHIFT,
    lctrl    = SDL_Scancode.SCANCODE_LCTRL,
    a        = SDL_Scancode.SCANCODE_A,
    b        = SDL_Scancode.SCANCODE_B,
    c        = SDL_Scancode.SCANCODE_C,
    d        = SDL_Scancode.SCANCODE_D,
    e        = SDL_Scancode.SCANCODE_E,
    f        = SDL_Scancode.SCANCODE_F,
    g        = SDL_Scancode.SCANCODE_G,
    h        = SDL_Scancode.SCANCODE_H,
    i        = SDL_Scancode.SCANCODE_I,
    j        = SDL_Scancode.SCANCODE_J,
    k        = SDL_Scancode.SCANCODE_K,
    l        = SDL_Scancode.SCANCODE_L,
    m        = SDL_Scancode.SCANCODE_M,
    n        = SDL_Scancode.SCANCODE_N,
    o        = SDL_Scancode.SCANCODE_O,
    p        = SDL_Scancode.SCANCODE_P,
    q        = SDL_Scancode.SCANCODE_Q,
    r        = SDL_Scancode.SCANCODE_R,
    s        = SDL_Scancode.SCANCODE_S,
    t        = SDL_Scancode.SCANCODE_T,
    u        = SDL_Scancode.SCANCODE_U,
    v        = SDL_Scancode.SCANCODE_V,
    w        = SDL_Scancode.SCANCODE_W,
    x        = SDL_Scancode.SCANCODE_X,
    y        = SDL_Scancode.SCANCODE_Y,
    z        = SDL_Scancode.SCANCODE_Z,
    equals   = SDL_Scancode.SCANCODE_EQUALS,
    minus    = SDL_Scancode.SCANCODE_MINUS,
    comma    = SDL_Scancode.SCANCODE_COMMA,
    backspace = SDL_Scancode.SCANCODE_BACKSPACE,
    return_  = SDL_Scancode.SCANCODE_RETURN,
    delete_  = SDL_Scancode.SCANCODE_DELETE,
    home     = SDL_Scancode.SCANCODE_HOME,
    end      = SDL_Scancode.SCANCODE_END,
    pageUp   = SDL_Scancode.SCANCODE_PAGEUP,
    pageDown = SDL_Scancode.SCANCODE_PAGEDOWN,
    rshift   = SDL_Scancode.SCANCODE_RSHIFT,
    rctrl    = SDL_Scancode.SCANCODE_RCTRL,
    lalt     = SDL_Scancode.SCANCODE_LALT,
    ralt     = SDL_Scancode.SCANCODE_RALT,
    period   = SDL_Scancode.SCANCODE_PERIOD,
    slash    = SDL_Scancode.SCANCODE_SLASH,
    kpPlus   = SDL_Scancode.SCANCODE_KP_PLUS,
    kpMinus  = SDL_Scancode.SCANCODE_KP_MINUS,
    up       = SDL_Scancode.SCANCODE_UP,
    down     = SDL_Scancode.SCANCODE_DOWN,
    left     = SDL_Scancode.SCANCODE_LEFT,
    right    = SDL_Scancode.SCANCODE_RIGHT,
    f1       = SDL_Scancode.SCANCODE_F1,
    f2       = SDL_Scancode.SCANCODE_F2,
    f3       = SDL_Scancode.SCANCODE_F3,
    f4       = SDL_Scancode.SCANCODE_F4,
    f5       = SDL_Scancode.SCANCODE_F5,
    f6       = SDL_Scancode.SCANCODE_F6,
    f7       = SDL_Scancode.SCANCODE_F7,
    f8       = SDL_Scancode.SCANCODE_F8,
    f9       = SDL_Scancode.SCANCODE_F9,
    f10      = SDL_Scancode.SCANCODE_F10,
    f11      = SDL_Scancode.SCANCODE_F11,
    f12      = SDL_Scancode.SCANCODE_F12,
    digit0   = SDL_Scancode.SCANCODE_0,
    digit1   = SDL_Scancode.SCANCODE_1,
    digit2   = SDL_Scancode.SCANCODE_2,
    digit3   = SDL_Scancode.SCANCODE_3,
    digit4   = SDL_Scancode.SCANCODE_4,
    digit5   = SDL_Scancode.SCANCODE_5,
    digit6   = SDL_Scancode.SCANCODE_6,
    digit7   = SDL_Scancode.SCANCODE_7,
    digit8   = SDL_Scancode.SCANCODE_8,
    digit9   = SDL_Scancode.SCANCODE_9,
}

/// SDL3 mouse button indices (1-based, matching SDL_BUTTON_*).
enum MouseButton : ubyte {
    left   = 1,
    middle = 2,
    right  = 3,
}

struct InputState {
    package enum MAX_KEYS = 512;
    package enum MAX_MOUSE_BUTTONS = 6; // indices 1..5 used (SDL button ids)
    private bool[MAX_KEYS] current;
    private bool[MAX_KEYS] keyPressedEdge;
    private bool[MAX_KEYS] keyReleasedEdge;

    private bool[MAX_MOUSE_BUTTONS] mouseCurrent;
    private bool[MAX_MOUSE_BUTTONS] mousePressedEdge;
    private bool[MAX_MOUSE_BUTTONS] mouseReleasedEdge;

    private float mouseX = 0, mouseY = 0;
    private float mouseDX = 0, mouseDY = 0;
    private float _wheelX = 0, _wheelY = 0;
    private bool _quit = false;
    private bool keepEdges = false;

    // What arrived after `beginLateEvents`; becomes the next frame's input in `beginFrame`.
    private bool _late = false;
    private bool[MAX_KEYS] lateKeyPressed;
    private bool[MAX_KEYS] lateKeyReleased;
    private bool[MAX_MOUSE_BUTTONS] lateMousePressed;
    private bool[MAX_MOUSE_BUTTONS] lateMouseReleased;
    private float lateDX = 0, lateDY = 0;
    private float lateWheelX = 0, lateWheelY = 0;
    private uint _lateTextStart = 0;

    private char[128] _textBuf;
    private uint _textLen = 0;

    /// Logical input action/axis bindings (`input.actions.bindKey(...)`).
    InputMap actions;

    Gamepads gamepads;

    @disable this(this);

    /// Explicitly close all open gamepad handles (also runs in `Gamepads.~this`).
    void destroy() nothrow @nogc {
        gamepads.closeAll();
    }

    /// Call once per frame before polling events.
    ///
    /// Press/release edges survive this call when `keepEdgesForNextFrame`
    /// was set, so a click drained just before a blocking present is still
    /// visible to the next update instead of being cleared unread.
    void beginFrame() nothrow @nogc {
        if (!keepEdges) {
            keyPressedEdge = lateKeyPressed;
            keyReleasedEdge = lateKeyReleased;
            mousePressedEdge = lateMousePressed;
            mouseReleasedEdge = lateMouseReleased;
        }
        keepEdges = false;
        mouseDX = lateDX;
        mouseDY = lateDY;
        _wheelX = lateWheelX;
        _wheelY = lateWheelY;
        uint kept = 0;
        if (_late) {
            kept = _textLen - _lateTextStart;
            foreach (i; 0 .. kept)
                _textBuf[i] = _textBuf[_lateTextStart + i];
            clearLate();
        }
        _textLen = kept;
        gamepads.beginFrame();
    }

    /// Mark that this frame's input was already consumed: press/release edges, mouse motion, wheel and text that
    /// arrive from here until the next `beginFrame` are delivered in the next frame instead of being dropped.
    /// `App.pumpEvents` calls this.
    void beginLateEvents() nothrow @nogc {
        if (!_late) {
            _late = true;
            _lateTextStart = _textLen;
        }
        gamepads.beginLateEvents();
    }

    private void clearLate() nothrow @nogc {
        _late = false;
        lateKeyPressed[] = false;
        lateKeyReleased[] = false;
        lateMousePressed[] = false;
        lateMouseReleased[] = false;
        lateDX = 0;
        lateDY = 0;
        lateWheelX = 0;
        lateWheelY = 0;
    }

    /// Keep edges set after this frame's update so the next `beginFrame`
    /// does not drop them. Used when events are pumped after input was
    /// already consumed (just before the swapchain wait).
    void keepEdgesForNextFrame() nothrow @nogc {
        keepEdges = true;
        gamepads.keepEdgesForNextFrame();
    }

    void clearKeyEdges() nothrow @nogc {
        keyPressedEdge[] = false;
        keyReleasedEdge[] = false;
        lateKeyPressed[] = false;
        lateKeyReleased[] = false;
    }

    void clearPointerEdges() nothrow @nogc {
        mousePressedEdge[] = false;
        mouseReleasedEdge[] = false;
        lateMousePressed[] = false;
        lateMouseReleased[] = false;
    }

    void clearGamepadEdges() nothrow @nogc {
        gamepads.clearEdges();
    }

    bool hasPendingEdges() const nothrow @nogc {
        foreach (i; 0 .. MAX_KEYS) {
            if (keyPressedEdge[i] || keyReleasedEdge[i]) return true;
        }
        foreach (i; 1 .. MAX_MOUSE_BUTTONS) {
            if (mousePressedEdge[i] || mouseReleasedEdge[i]) return true;
        }
        if (gamepads.hasPendingEdges()) return true;
        return false;
    }

    private void releaseAllMouseButtons() nothrow @nogc {
        foreach (i; 1 .. MAX_MOUSE_BUTTONS) {
            if (mouseCurrent[i]) {
                mouseReleasedEdge[i] = true;
                if (_late) lateMouseReleased[i] = true;
                mouseCurrent[i] = false;
            }
        }
    }

    /// Process a single SDL event.
    void processEvent(ref const SDL_Event ev) nothrow @nogc @trusted {
        switch (ev.type) {
            case SDL_EVENT_QUIT:
                () @trusted { fprintf(stderr, "[INPUT] SDL_EVENT_QUIT received\n"); }();
                _quit = true;
                break;
            case SDL_EVENT_KEY_DOWN:
                injectKeyDown(cast(Key) ev.key.scancode);
                break;
            case SDL_EVENT_KEY_UP:
                injectKeyUp(cast(Key) ev.key.scancode);
                break;
            case SDL_EVENT_TEXT_INPUT:
                if (ev.text.text !is null) {
                    import core.stdc.string : strlen;
                    immutable size_t len = strlen(ev.text.text);
                    foreach (i; 0 .. len) {
                        if (_textLen < _textBuf.length) {
                            _textBuf[_textLen++] = ev.text.text[i];
                        }
                    }
                }
                break;
            case SDL_EVENT_MOUSE_MOTION:
                injectMouseMove(ev.motion.x, ev.motion.y, ev.motion.xrel, ev.motion.yrel);
                break;
            case SDL_EVENT_MOUSE_BUTTON_DOWN:
                mouseX = ev.button.x;
                mouseY = ev.button.y;
                injectMouseButton(cast(MouseButton) ev.button.button, true);
                break;
            case SDL_EVENT_MOUSE_BUTTON_UP:
                mouseX = ev.button.x;
                mouseY = ev.button.y;
                injectMouseButton(cast(MouseButton) ev.button.button, false);
                break;
            case SDL_EVENT_MOUSE_WHEEL:
                injectWheel(ev.wheel.x, ev.wheel.y);
                break;
            case SDL_EVENT_WINDOW_FOCUS_LOST:
                // Without pointer capture, a release outside the window never
                // arrives. Drop held buttons so the UI cannot stay stuck down.
                releaseAllMouseButtons();
                break;
            case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
                () @trusted { fprintf(stderr, "[INPUT] SDL_EVENT_WINDOW_CLOSE_REQUESTED received\n"); }();
                _quit = true;
                break;
            case SDL_EVENT_GAMEPAD_AXIS_MOTION:
            case SDL_EVENT_GAMEPAD_BUTTON_DOWN:
            case SDL_EVENT_GAMEPAD_BUTTON_UP:
            case SDL_EVENT_GAMEPAD_ADDED:
            case SDL_EVENT_GAMEPAD_REMOVED:
            case SDL_EVENT_GAMEPAD_REMAPPED:
                gamepads.processEvent(ev);
                break;
            default:
                break;
        }
    }

    /// Inject a synthetic key-down event (preserves exact press-edge tracking).
    void injectKeyDown(Key k) nothrow @nogc {
        immutable uint sc = cast(uint) k;
        if (sc < MAX_KEYS) {
            if (!current[sc]) {
                keyPressedEdge[sc] = true;
                if (_late) lateKeyPressed[sc] = true;
            }
            current[sc] = true;
        }
    }

    /// Inject a synthetic key-up event (preserves exact release-edge tracking).
    void injectKeyUp(Key k) nothrow @nogc {
        immutable uint sc = cast(uint) k;
        if (sc < MAX_KEYS) {
            if (current[sc]) {
                keyReleasedEdge[sc] = true;
                if (_late) lateKeyReleased[sc] = true;
            }
            current[sc] = false;
        }
    }

    /// Inject synthetic absolute mouse position and relative delta.
    void injectMouseMove(float x, float y, float dx, float dy) nothrow @nogc {
        mouseX = x;
        mouseY = y;
        injectMouseDelta(dx, dy);
    }

    /// Inject synthetic relative mouse motion delta without overwriting absolute position.
    void injectMouseDelta(float dx, float dy) nothrow @nogc {
        mouseDX += dx;
        mouseDY += dy;
        if (_late) {
            lateDX += dx;
            lateDY += dy;
        }
    }

    /// Inject a synthetic mouse button press (`down = true`) or release (`down = false`).
    void injectMouseButton(MouseButton b, bool down) nothrow @nogc {
        immutable uint btn = cast(uint) b;
        if (btn > 0 && btn < MAX_MOUSE_BUTTONS) {
            if (down) {
                if (!mouseCurrent[btn]) {
                    mousePressedEdge[btn] = true;
                    if (_late) lateMousePressed[btn] = true;
                }
                mouseCurrent[btn] = true;
            } else {
                if (mouseCurrent[btn]) {
                    mouseReleasedEdge[btn] = true;
                    if (_late) lateMouseReleased[btn] = true;
                }
                mouseCurrent[btn] = false;
            }
        }
    }

    /// Inject synthetic mouse wheel scroll delta.
    void injectWheel(float dx, float dy) nothrow @nogc {
        _wheelX += dx;
        _wheelY += dy;
        if (_late) {
            lateWheelX += dx;
            lateWheelY += dy;
        }
    }

    bool keyDown(Key k)    const nothrow @nogc { return current[k]; }
    bool keyPressed(Key k) const nothrow @nogc { return keyPressedEdge[k]; }
    bool keyUp(Key k)      const nothrow @nogc { return keyReleasedEdge[k]; }

    bool mouseDown(MouseButton b) const nothrow @nogc {
        return mouseCurrent[b];
    }
    bool mousePressed(MouseButton b) const nothrow @nogc {
        return mousePressedEdge[b];
    }
    bool mouseUp(MouseButton b) const nothrow @nogc {
        return mouseReleasedEdge[b];
    }

    bool quitRequested() const nothrow @nogc { return _quit; }

    float mx() const nothrow @nogc { return mouseX; }
    float my() const nothrow @nogc { return mouseY; }
    float mdx() const nothrow @nogc { return mouseDX; }
    float mdy() const nothrow @nogc { return mouseDY; }

    /// Horizontal scroll delta this frame (SDL wheel.x, accumulated).
    float wheelX() const nothrow @nogc { return _wheelX; }
    /// Vertical scroll delta this frame (SDL wheel.y, accumulated). Positive = away from user.
    float wheelY() const nothrow @nogc { return _wheelY; }

    /// UTF-8 characters received via SDL_EVENT_TEXT_INPUT during this frame.
    const(char)[] textInput() return const nothrow @nogc {
        return _textBuf[0 .. _textLen];
    }

    /// True if Ctrl is currently pressed.
    bool ctrlDown() const nothrow @nogc { return keyDown(Key.lctrl) || keyDown(Key.rctrl); }
    /// True if Shift is currently pressed.
    bool shiftDown() const nothrow @nogc { return keyDown(Key.lshift) || keyDown(Key.rshift); }
    /// True if Alt is currently pressed.
    bool altDown() const nothrow @nogc { return keyDown(Key.lalt) || keyDown(Key.ralt); }

    // -----------------------------------------------------------------------
    // Gamepad (Xbox / standard controller) convenience queries
    // -----------------------------------------------------------------------

    bool padConnected(uint slot = 0) const pure nothrow @nogc { return gamepads.isConnected(slot); }
    uint padCount() const pure nothrow @nogc { return gamepads.connectedCount(); }
    int firstPad() const pure nothrow @nogc { return gamepads.firstConnectedSlot(); }
    const(GamepadState)* pad(uint slot = 0) const return pure nothrow @nogc { return gamepads.pad(slot); }

    bool padDown(PadButton b, uint slot = 0) const pure nothrow @nogc { return gamepads.buttonDown(b, slot); }
    bool padPressed(PadButton b, uint slot = 0) const pure nothrow @nogc { return gamepads.buttonPressed(b, slot); }
    bool padUp(PadButton b, uint slot = 0) const pure nothrow @nogc { return gamepads.buttonUp(b, slot); }

    Vec2 padLeftStick(uint slot = 0) const pure nothrow @nogc { return gamepads.leftStick(slot); }
    Vec2 padRightStick(uint slot = 0) const pure nothrow @nogc { return gamepads.rightStick(slot); }
    float padLeftTrigger(uint slot = 0) const pure nothrow @nogc { return gamepads.leftTrigger(slot); }
    float padRightTrigger(uint slot = 0) const pure nothrow @nogc { return gamepads.rightTrigger(slot); }

    bool padRumble(uint slot, float lowFreq, float highFreq, uint durationMs) nothrow @nogc {
        return gamepads.rumble(slot, lowFreq, highFreq, durationMs);
    }

    bool padRumbleTriggers(uint slot, float left, float right, uint durationMs) nothrow @nogc {
        return gamepads.rumbleTriggers(slot, left, right, durationMs);
    }

    void stopPadRumble(uint slot = 0) nothrow @nogc {
        gamepads.stopRumble(slot);
    }

    // -----------------------------------------------------------------------
    // Action / Axis Mapping convenience queries
    // -----------------------------------------------------------------------

    bool actionDown(scope const(char)[] action, uint padSlot = 0) const nothrow @nogc {
        return actions.isDown(action, this, padSlot);
    }
    bool actionPressed(scope const(char)[] action, uint padSlot = 0) const nothrow @nogc {
        return actions.isPressed(action, this, padSlot);
    }
    bool actionUp(scope const(char)[] action, uint padSlot = 0) const nothrow @nogc {
        return actions.isUp(action, this, padSlot);
    }
    float actionStrength(scope const(char)[] action, uint padSlot = 0) const nothrow @nogc {
        return actions.strength(action, this, padSlot);
    }
    Vec2 axis2D(scope const(char)[] negX, scope const(char)[] posX,
                scope const(char)[] negY, scope const(char)[] posY,
                uint padSlot = 0) const nothrow @nogc {
        return actions.axis2D(negX, posX, negY, posY, this, padSlot);
    }
}

private void pushButton(ref InputState s, uint type, ubyte button) @trusted {
    SDL_Event ev = SDL_Event.init;
    ev.type = type;
    ev.button.button = button;
    ev.button.x = 4;
    ev.button.y = 5;
    s.processEvent(ev);
}

unittest {
    InputState s;
    s.beginFrame();

    pushButton(s, SDL_EVENT_MOUSE_BUTTON_DOWN, MouseButton.left);
    pushButton(s, SDL_EVENT_MOUSE_BUTTON_UP, MouseButton.left);

    // Down and up in the same poll must both be visible. Comparing only the
    // level at frame end drops the click, which is what happens when a stall
    // delivers the whole click in one SDL_PollEvent loop.
    assert(s.mousePressed(MouseButton.left));
    assert(s.mouseUp(MouseButton.left));
    assert(!s.mouseDown(MouseButton.left));

    s.keepEdgesForNextFrame();
    s.beginFrame();
    assert(s.mousePressed(MouseButton.left));
    assert(s.mouseUp(MouseButton.left));
    s.clearPointerEdges();
    assert(!s.mousePressed(MouseButton.left));
    assert(!s.mouseUp(MouseButton.left));

    s.beginFrame();
    pushButton(s, SDL_EVENT_MOUSE_BUTTON_DOWN, MouseButton.left);
    s.clearPointerEdges();
    s.beginFrame();
    assert(s.mouseDown(MouseButton.left));
    assert(!s.mousePressed(MouseButton.left));
}

@("input: events pumped after the frame's input was consumed reach the next frame")
@trusted unittest {
    InputState s;
    s.beginFrame();
    pushButton(s, SDL_EVENT_MOUSE_BUTTON_DOWN, MouseButton.right);
    s.beginLateEvents();

    SDL_Event ev = SDL_Event.init;
    ev.type = SDL_EVENT_KEY_DOWN;
    ev.key.scancode = SDL_Scancode.SCANCODE_ESCAPE;
    s.processEvent(ev);
    ev = SDL_Event.init;
    ev.type = SDL_EVENT_MOUSE_WHEEL;
    ev.wheel.y = 2;
    s.processEvent(ev);
    ev = SDL_Event.init;
    ev.type = SDL_EVENT_MOUSE_MOTION;
    ev.motion.xrel = 3;
    s.processEvent(ev);
    ev = SDL_Event.init;
    ev.type = SDL_EVENT_TEXT_INPUT;
    ev.text.text = "hi".ptr;
    s.processEvent(ev);

    s.beginFrame();
    assert(s.keyPressed(Key.escape) && s.keyDown(Key.escape));
    assert(!s.mousePressed(MouseButton.right)); // seen last frame, not late
    assert(s.wheelY() == 2 && s.mdx() == 3 && s.textInput() == "hi");

    s.beginFrame();
    assert(!s.keyPressed(Key.escape) && s.keyDown(Key.escape));
    assert(s.wheelY() == 0 && s.mdx() == 0 && s.textInput().length == 0);
}

@("input: synthetic injection preserves key, mouse, and wheel edge tracking")
@safe nothrow @nogc unittest {
    InputState s;
    s.beginFrame();

    s.injectKeyDown(Key.w);
    assert(s.keyPressed(Key.w) && s.keyDown(Key.w) && !s.keyUp(Key.w));

    // Next frame while still held: pressed edge clears, down remains true.
    s.beginFrame();
    s.injectKeyDown(Key.w); // duplicate down must not re-trigger pressed edge
    assert(!s.keyPressed(Key.w) && s.keyDown(Key.w));

    // Release edge
    s.beginFrame();
    s.injectKeyUp(Key.w);
    assert(!s.keyPressed(Key.w) && !s.keyDown(Key.w) && s.keyUp(Key.w));

    // Mouse move, delta, button, wheel
    s.beginFrame();
    s.injectMouseMove(100.0f, 200.0f, 12.0f, -4.0f);
    s.injectMouseButton(MouseButton.left, true);
    s.injectWheel(0.0f, 1.5f);
    assert(s.mx() == 100.0f && s.my() == 200.0f);
    assert(s.mdx() == 12.0f && s.mdy() == -4.0f);
    assert(s.mousePressed(MouseButton.left) && s.mouseDown(MouseButton.left));
    assert(s.wheelY() == 1.5f);

    s.beginFrame();
    assert(!s.mousePressed(MouseButton.left) && s.mouseDown(MouseButton.left));
    assert(s.mdx() == 0.0f && s.mdy() == 0.0f && s.wheelY() == 0.0f);
    s.injectMouseButton(MouseButton.left, false);
    assert(s.mouseUp(MouseButton.left) && !s.mouseDown(MouseButton.left));
}
