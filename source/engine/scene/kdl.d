/// Minimal pure-D `@safe` tokenizer, AST parser, and canonical formatter for
/// Dawnforge's strict KDL scene subset (`*.dfscene`).
///
/// Grammar:
///   document := (comment | node)*
///   node     := ident arg_or_prop* ('{' node* '}')? (newline | ';')
///   value    := string | number | bool | ident | '(' number (',' number){1,3} ')'
///
/// Every node, positional argument, and property records its exact 1-based
/// `SourceSpan(line, col)` for diagnostics.
module engine.scene.kdl;

import std.array : appender, Appender;
import std.conv : to;
import std.format : formattedWrite;
import std.math : isFinite, isNaN;

@safe:

/// 1-based source location inside a `.dfscene` file.
struct SourceSpan {
    uint line = 0;
    uint col = 0;

    bool valid() const pure nothrow @nogc {
        return line > 0;
    }
}

enum KdlValueKind : ubyte {
    string_,
    int_,
    float_,
    bool_,
    ident,
    tuple,
}

struct KdlValue {
    KdlValueKind kind = KdlValueKind.string_;
    string strVal;
    long intVal = 0;
    double floatVal = 0.0;
    bool boolVal = false;
    double[] tupleVals;

    static KdlValue fromString(string s) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.string_;
        v.strVal = s;
        return v;
    }

    static KdlValue fromInt(long n) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.int_;
        v.intVal = n;
        v.floatVal = cast(double) n;
        return v;
    }

    static KdlValue fromFloat(double f) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.float_;
        v.floatVal = f;
        return v;
    }

    static KdlValue fromBool(bool b) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.bool_;
        v.boolVal = b;
        return v;
    }

    static KdlValue fromIdent(string id) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.ident;
        v.strVal = id;
        return v;
    }

    static KdlValue fromTuple(double[] vals) pure nothrow {
        KdlValue v;
        v.kind = KdlValueKind.tuple;
        v.tupleVals = vals;
        return v;
    }

    bool isNumber() const pure nothrow @nogc {
        return kind == KdlValueKind.int_ || kind == KdlValueKind.float_;
    }

    double asDouble() const pure nothrow @nogc {
        return kind == KdlValueKind.int_ ? cast(double) intVal : floatVal;
    }

    float asFloat() const pure nothrow @nogc {
        return cast(float) asDouble();
    }
}

struct KdlArg {
    KdlValue value;
    SourceSpan span;
}

struct KdlProp {
    string key;
    KdlValue value;
    SourceSpan span;
    SourceSpan valueSpan;
}

struct KdlNode {
    string name;
    KdlArg[] args;
    KdlProp[] props;
    KdlNode[] children;
    SourceSpan span;
    string[] leadingComments;
}

struct KdlDocument {
    KdlNode[] nodes;
    string[] trailingComments;
}

class KdlParseException : Exception {
    SourceSpan span;

    this(SourceSpan span, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe {
        this.span = span;
        super(msg, file, line);
    }
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

/// Parse a strict KDL document. Throws `KdlParseException` with 1-based `SourceSpan` on syntax error.
KdlDocument parseKdl(string text) {
    auto p = KdlParser(text);
    return p.parseDocument();
}

private struct KdlParser {
    string src;
    size_t pos = 0;
    uint line = 1;
    uint col = 1;

    bool eof() const pure nothrow @nogc {
        return pos >= src.length;
    }

    char peek(size_t offset = 0) const pure nothrow @nogc {
        return (pos + offset < src.length) ? src[pos + offset] : '\0';
    }

    SourceSpan here() const pure nothrow @nogc {
        return SourceSpan(line, col);
    }

    char advance() pure nothrow @nogc {
        if (pos >= src.length)
            return '\0';
        immutable ch = src[pos++];
        if (ch == '\n') {
            line++;
            col = 1;
        } else {
            col++;
        }
        return ch;
    }

    void skipHorizontalWs() pure nothrow @nogc {
        while (!eof()) {
            immutable ch = peek();
            if (ch == ' ' || ch == '\t' || ch == '\r') {
                advance();
            } else if (ch == '\\') {
                // Line continuation: '\' followed by optional horizontal ws + newline.
                size_t look = pos + 1;
                while (look < src.length && (src[look] == ' ' || src[look] == '\t' || src[look] == '\r'))
                    look++;
                if (look < src.length && src[look] == '\n') {
                    while (pos <= look)
                        advance();
                    continue;
                }
                break;
            } else {
                break;
            }
        }
    }

    void skipCommentLine(ref string[] comments) {
        // Assumes `//` at current pos.
        advance();
        advance();
        if (peek() == ' ')
            advance();
        immutable start = pos;
        while (!eof() && peek() != '\n')
            advance();
        size_t end = pos;
        while (end > start && (src[end - 1] == '\r' || src[end - 1] == ' ' || src[end - 1] == '\t'))
            end--;
        comments ~= src[start .. end];
        if (peek() == '\n')
            advance();
    }

    KdlDocument parseDocument() {
        KdlDocument doc;
        string[] pendingComments;

        while (!eof()) {
            skipHorizontalWs();
            if (eof())
                break;
            immutable ch = peek();
            if (ch == '\n' || ch == ';') {
                advance();
                continue;
            }
            if (ch == '/' && peek(1) == '/') {
                skipCommentLine(pendingComments);
                continue;
            }
            if (ch == '}') {
                throw new KdlParseException(here(), "unexpected '}' at top level");
            }
            auto node = parseNode(pendingComments);
            pendingComments = null;
            doc.nodes ~= node;
        }
        doc.trailingComments = pendingComments;
        return doc;
    }

    KdlNode parseNode(ref string[] leadingComments) {
        KdlNode node;
        node.span = here();
        node.leadingComments = leadingComments;
        leadingComments = null;

        node.name = parseIdent("expected node name");

        while (true) {
            skipHorizontalWs();
            if (eof())
                break;
            immutable ch = peek();
            if (ch == '\n' || ch == ';') {
                advance();
                break;
            }
            if (ch == '/' && peek(1) == '/') {
                string[] ignored;
                skipCommentLine(ignored);
                break;
            }
            if (ch == '}') {
                // Closing brace terminates the node without consuming '}'.
                break;
            }
            if (ch == '{') {
                node.children = parseChildren();
                skipHorizontalWs();
                if (peek() == ';')
                    advance();
                else if (peek() == '\n')
                    advance();
                else if (peek() == '/' && peek(1) == '/') {
                    string[] ignored;
                    skipCommentLine(ignored);
                } else if (!eof() && peek() != '}') {
                    throw new KdlParseException(here(), "expected newline, ';', or '}' after node block");
                }
                break;
            }

            // Positional arg or key=value property.
            immutable itemSpan = here();
            if (isIdentStart(ch)) {
                immutable ident = parseIdent("expected identifier");
                skipHorizontalWs();
                if (peek() == '=') {
                    advance(); // '='
                    skipHorizontalWs();
                    immutable valSpan = here();
                    auto val = parseValue();
                    node.props ~= KdlProp(ident, val, itemSpan, valSpan);
                } else {
                    KdlValue val;
                    if (ident == "true")
                        val = KdlValue.fromBool(true);
                    else if (ident == "false")
                        val = KdlValue.fromBool(false);
                    else
                        val = KdlValue.fromIdent(ident);
                    node.args ~= KdlArg(val, itemSpan);
                }
            } else {
                auto val = parseValue();
                node.args ~= KdlArg(val, itemSpan);
            }
        }

        return node;
    }

    KdlNode[] parseChildren() {
        immutable openSpan = here();
        advance(); // '{'
        KdlNode[] children;
        string[] pending;

        while (!eof()) {
            skipHorizontalWs();
            if (eof())
                break;
            immutable ch = peek();
            if (ch == '\n' || ch == ';') {
                advance();
                continue;
            }
            if (ch == '/' && peek(1) == '/') {
                skipCommentLine(pending);
                continue;
            }
            if (ch == '}') {
                advance();
                return children;
            }
            children ~= parseNode(pending);
            pending = null;
        }
        throw new KdlParseException(openSpan, "unterminated '{' block");
    }

    KdlValue parseValue() {
        if (eof())
            throw new KdlParseException(here(), "expected value, got end of file");
        immutable ch = peek();
        if (ch == '"')
            return KdlValue.fromString(parseString());
        if (ch == '(')
            return KdlValue.fromTuple(parseTuple());
        if (isNumberStart(ch))
            return parseNumber();
        if (isIdentStart(ch)) {
            immutable id = parseIdent("expected value");
            if (id == "true") return KdlValue.fromBool(true);
            if (id == "false") return KdlValue.fromBool(false);
            return KdlValue.fromIdent(id);
        }
        throw new KdlParseException(here(), "unexpected character '" ~ ch ~ "' where value was expected");
    }

    string parseString() {
        immutable startSpan = here();
        advance(); // '"'
        auto app = appender!string();
        while (!eof()) {
            immutable ch = advance();
            if (ch == '"')
                return app.data;
            if (ch == '\n')
                throw new KdlParseException(startSpan, "unterminated string literal");
            if (ch == '\\') {
                if (eof())
                    throw new KdlParseException(startSpan, "unterminated escape in string");
                immutable esc = advance();
                switch (esc) {
                    case '"':  app.put('"'); break;
                    case '\\': app.put('\\'); break;
                    case 'n':  app.put('\n'); break;
                    case 'r':  app.put('\r'); break;
                    case 't':  app.put('\t'); break;
                    case 'b':  app.put('\b'); break;
                    case 'f':  app.put('\f'); break;
                    case 'u':
                        uint cp = 0;
                        foreach (_; 0 .. 4) {
                            if (eof())
                                throw new KdlParseException(here(), "incomplete \\uXXXX escape");
                            immutable h = advance();
                            cp <<= 4;
                            if (h >= '0' && h <= '9') cp |= (h - '0');
                            else if (h >= 'a' && h <= 'f') cp |= (h - 'a' + 10);
                            else if (h >= 'A' && h <= 'F') cp |= (h - 'A' + 10);
                            else throw new KdlParseException(here(), "invalid hex digit in \\uXXXX escape");
                        }
                        app.put(cast(dchar) cp);
                        break;
                    default:
                        throw new KdlParseException(here(), "unknown escape sequence '\\" ~ esc ~ "'");
                }
            } else {
                app.put(ch);
            }
        }
        throw new KdlParseException(startSpan, "unterminated string literal");
    }

    double[] parseTuple() {
        immutable openSpan = here();
        advance(); // '('
        double[] vals;

        while (true) {
            skipTupleWs();
            if (eof())
                throw new KdlParseException(openSpan, "unterminated '(' tuple");
            if (peek() == ')') {
                if (vals.length == 0)
                    throw new KdlParseException(here(), "empty tuple '()' is not allowed");
                advance();
                break;
            }
            if (!isNumberStart(peek()))
                throw new KdlParseException(here(), "expected number inside vector tuple");
            auto num = parseNumber();
            vals ~= num.asDouble();

            skipTupleWs();
            if (eof())
                throw new KdlParseException(openSpan, "unterminated '(' tuple");
            if (peek() == ',') {
                advance();
                continue;
            }
            if (peek() == ')') {
                advance();
                break;
            }
            throw new KdlParseException(here(), "expected ',' or ')' in vector tuple");
        }

        if (vals.length < 2 || vals.length > 4)
            throw new KdlParseException(openSpan, "vector tuple must have 2, 3, or 4 components");
        return vals;
    }

    void skipTupleWs() pure nothrow @nogc {
        while (!eof()) {
            immutable ch = peek();
            if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')
                advance();
            else
                break;
        }
    }

    KdlValue parseNumber() {
        immutable startSpan = here();
        immutable start = pos;
        bool isFloat = false;

        if (peek() == '+' || peek() == '-')
            advance();

        size_t digits = 0;
        while (!eof() && peek() >= '0' && peek() <= '9') {
            advance();
            digits++;
        }
        if (digits == 0)
            throw new KdlParseException(startSpan, "invalid number");

        if (peek() == '.') {
            isFloat = true;
            advance();
            size_t fracDigits = 0;
            while (!eof() && peek() >= '0' && peek() <= '9') {
                advance();
                fracDigits++;
            }
            if (fracDigits == 0)
                throw new KdlParseException(startSpan, "expected digits after '.'");
        }

        if (peek() == 'e' || peek() == 'E') {
            isFloat = true;
            advance();
            if (peek() == '+' || peek() == '-')
                advance();
            size_t expDigits = 0;
            while (!eof() && peek() >= '0' && peek() <= '9') {
                advance();
                expDigits++;
            }
            if (expDigits == 0)
                throw new KdlParseException(startSpan, "expected exponent digits");
        }

        immutable raw = src[start .. pos];
        if (!isFloat) {
            try {
                return KdlValue.fromInt(raw.to!long());
            } catch (Exception) {
                throw new KdlParseException(startSpan, "integer out of range: " ~ raw);
            }
        }
        try {
            immutable d = raw.to!double();
            if (!isFinite(d))
                throw new KdlParseException(startSpan, "non-finite float: " ~ raw);
            return KdlValue.fromFloat(d);
        } catch (KdlParseException e) {
            throw e;
        } catch (Exception) {
            throw new KdlParseException(startSpan, "invalid float: " ~ raw);
        }
    }

    string parseIdent(string errMsg) {
        immutable startSpan = here();
        if (eof() || !isIdentStart(peek()))
            throw new KdlParseException(startSpan, errMsg);
        immutable start = pos;
        advance();
        while (!eof() && isIdentContinue(peek()))
            advance();
        return src[start .. pos];
    }

    bool isNumberStart(char ch) const pure nothrow @nogc {
        if (ch >= '0' && ch <= '9')
            return true;
        if (ch == '-' || ch == '+') {
            immutable next = peek(1);
            return next >= '0' && next <= '9';
        }
        return false;
    }
}

private bool isIdentStart(char ch) pure nothrow @nogc {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_';
}

private bool isIdentContinue(char ch) pure nothrow @nogc {
    return isIdentStart(ch) || (ch >= '0' && ch <= '9') || ch == '-' || ch == '.';
}

// ---------------------------------------------------------------------------
// Canonical Formatter
// ---------------------------------------------------------------------------

/// Format a `KdlDocument` into canonical `.dfscene` text.
string formatKdl(const KdlDocument doc) {
    auto app = appender!string();
    foreach (i, ref const node; doc.nodes) {
        if (i > 0)
            app.put('\n');
        writeNode(app, node, 0);
    }
    if (doc.trailingComments.length > 0) {
        if (doc.nodes.length > 0)
            app.put('\n');
        foreach (c; doc.trailingComments) {
            app.put("// ");
            app.put(c);
            app.put('\n');
        }
    }
    return app.data;
}

private void writeIndent(ref Appender!string app, uint depth) pure nothrow {
    foreach (_; 0 .. depth)
        app.put("    ");
}

private void writeNode(ref Appender!string app, const ref KdlNode node, uint depth) {
    foreach (c; node.leadingComments) {
        writeIndent(app, depth);
        if (c.length > 0) {
            app.put("// ");
            app.put(c);
        } else {
            app.put("//");
        }
        app.put('\n');
    }

    writeIndent(app, depth);
    app.put(node.name);
    foreach (ref const a; node.args) {
        app.put(' ');
        writeValue(app, a.value);
    }
    foreach (ref const p; node.props) {
        app.put(' ');
        app.put(p.key);
        app.put('=');
        writeValue(app, p.value);
    }
    if (node.children.length > 0) {
        app.put(" {\n");
        foreach (ref const child; node.children)
            writeNode(app, child, depth + 1);
        writeIndent(app, depth);
        app.put('}');
    }
    app.put('\n');
}

private void writeValue(ref Appender!string app, const ref KdlValue v) {
    final switch (v.kind) {
        case KdlValueKind.string_:
            writeKdlString(app, v.strVal);
            break;
        case KdlValueKind.int_:
            app.formattedWrite("%d", v.intVal);
            break;
        case KdlValueKind.float_:
            writeCompactDouble(app, v.floatVal);
            break;
        case KdlValueKind.bool_:
            app.put(v.boolVal ? "true" : "false");
            break;
        case KdlValueKind.ident:
            app.put(v.strVal);
            break;
        case KdlValueKind.tuple:
            app.put('(');
            foreach (i, val; v.tupleVals) {
                if (i > 0)
                    app.put(", ");
                writeCompactDouble(app, val);
            }
            app.put(')');
            break;
    }
}

private void writeKdlString(ref Appender!string app, string s) pure {
    app.put('"');
    foreach (dchar ch; s) {
        switch (ch) {
            case '"':  app.put(`\"`); break;
            case '\\': app.put(`\\`); break;
            case '\b': app.put(`\b`); break;
            case '\f': app.put(`\f`); break;
            case '\n': app.put(`\n`); break;
            case '\r': app.put(`\r`); break;
            case '\t': app.put(`\t`); break;
            default:
                if (ch < 0x20)
                    app.formattedWrite("\\u%04x", cast(uint) ch);
                else
                    app.put(ch);
        }
    }
    app.put('"');
}

private void writeCompactDouble(ref Appender!string app, double d) {
    if (isNaN(d) || !isFinite(d)) {
        app.put('0');
        return;
    }
    if (d == 0.0) {
        app.put('0');
        return;
    }
    // Round tiny float noise around integers when coming from f32.
    immutable asInt = cast(long) d;
    if (d == cast(double) asInt && d >= -9e15 && d <= 9e15) {
        app.formattedWrite("%d", asInt);
    } else {
        app.formattedWrite("%.6g", d);
    }
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("kdl.parseAndFormatRoundTrip") unittest {
    immutable src =
`// arena_01.dfscene — Dawnforge declarative scene
scene "arena_01" ibl="procedural_default"

entity "Crate" pos=(3.5, 3.75, -1.5) rot=(-15, 130, 0) {
    mesh "assets/models/crate.asset.json"
    physics static triangleMesh
}

entity "Sun" pos=(0, 2, 0) {
    light directional intensity=2.5 shadows=true
}
`;

    auto doc = parseKdl(src);
    assert(doc.nodes.length == 3);

    assert(doc.nodes[0].name == "scene");
    assert(doc.nodes[0].span == SourceSpan(2, 1));
    assert(doc.nodes[0].leadingComments == ["arena_01.dfscene — Dawnforge declarative scene"]);
    assert(doc.nodes[0].args.length == 1 && doc.nodes[0].args[0].value.strVal == "arena_01");
    assert(doc.nodes[0].props.length == 1 && doc.nodes[0].props[0].key == "ibl");
    assert(doc.nodes[0].props[0].span == SourceSpan(2, 18));

    auto crate = doc.nodes[1];
    assert(crate.name == "entity");
    assert(crate.span == SourceSpan(4, 1));
    assert(crate.props[0].key == "pos");
    assert(crate.props[0].value.kind == KdlValueKind.tuple);
    assert(crate.props[0].value.tupleVals == [3.5, 3.75, -1.5]);
    assert(crate.props[1].key == "rot");
    assert(crate.props[1].value.tupleVals == [-15.0, 130.0, 0.0]);
    assert(crate.children.length == 2);
    assert(crate.children[0].name == "mesh");
    assert(crate.children[0].span == SourceSpan(5, 5));
    assert(crate.children[1].name == "physics");
    assert(crate.children[1].args.length == 2);
    assert(crate.children[1].args[0].value.kind == KdlValueKind.ident);
    assert(crate.children[1].args[0].value.strVal == "static");
    assert(crate.children[1].args[1].value.strVal == "triangleMesh");

    auto sun = doc.nodes[2];
    assert(sun.children[0].props[1].key == "shadows");
    assert(sun.children[0].props[1].value.kind == KdlValueKind.bool_);
    assert(sun.children[0].props[1].value.boolVal == true);

    immutable formatted = formatKdl(doc);
    assert(formatted == src);
    assert(formatKdl(parseKdl(formatted)) == formatted);
}

@("kdl.semicolonsEscapesAndContinuations") unittest {
    immutable src =
"entity \"A\\nB\" pos=(1, 2) { cube; material preset=\"matte_white\" }\n" ~
"entity \"Cont\" \\\n    pos=(1e-2, -3.5, 0, 1)\n";
    auto doc = parseKdl(src);
    assert(doc.nodes.length == 2);
    assert(doc.nodes[0].args[0].value.strVal == "A\nB");
    assert(doc.nodes[0].children.length == 2);
    assert(doc.nodes[0].children[0].name == "cube");
    assert(doc.nodes[0].children[1].props[0].value.strVal == "matte_white");
    assert(doc.nodes[1].props[0].value.tupleVals.length == 4);
}

@("kdl.syntaxErrorsReportExactSpan") unittest {
    static SourceSpan parseErrSpan(string s) {
        try {
            parseKdl(s);
            assert(false, "expected KdlParseException");
        } catch (KdlParseException e) {
            return e.span;
        }
    }

    assert(parseErrSpan("scene \"ok\"\nentity \"bad\" pos=(1, 2, \"x\")\n") == SourceSpan(2, 25));
    assert(parseErrSpan("entity \"unterminated\n") == SourceSpan(1, 8));
    assert(parseErrSpan("entity \"a\" {\n    cube\n") == SourceSpan(1, 12));
    assert(parseErrSpan("}") == SourceSpan(1, 1));
    assert(parseErrSpan("entity \"a\" pos=(1)\n") == SourceSpan(1, 16));
}
