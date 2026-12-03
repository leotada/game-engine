/// Dawnforge unified quiet CLI (`df`).
module tools.df.main;

import std.stdio : stderr, writeln, writefln;
import tools.df.api_index : runApiCommand;
import tools.df.check : runCheckCommand;

@safe:

version (unittest) {
    // `dub test --config=df` injects its own test main.
} else {
    int main(string[] args) {
        if (args.length < 2) {
            printHelp();
            return 0;
        }

        immutable cmd = args[1];
        const(string)[] rest = args.length > 2 ? args[2 .. $] : [];

        switch (cmd) {
            case "check":
                return runCheckCommand(rest);
            case "api":
                return runApiCommand(rest);
            case "scene":
                errLine("df scene: planned in Phase AI-2 (KDL .dfscene & reflection validation)");
                return 2;
            case "shader":
                errLine("df shader: planned in Phase AI-3 (offline WGSL validation)");
                return 2;
            case "sim":
                errLine("df sim: planned in Phase AI-4 (headless simulation & Textual World Oracle)");
                return 2;
            case "asset":
                errLine("df asset: planned in Phase AI-2/AI-5");
                return 2;
            case "live":
                errLine("df live: planned in Phase AI-8 (optional Unix-socket runtime IPC)");
                return 2;
            case "help", "-h", "--help":
                printHelp();
                return 0;
            case "--version", "-v":
                writeln("df (dawnforge CLI) 0.1.0");
                return 0;
            default:
                errLine("df: unknown command `" ~ cmd ~ "` (run `df help`)");
                return 2;
        }
    }
}

private void errLine(string msg) @trusted {
    stderr.writeln(msg);
}

private void printHelp() @safe {
    writeln(
`df — Dawnforge unified CLI

Usage:
  df api [query] [--search <sub|q>] [--rebuild] [--full] [--json]
      Query public engine.* APIs from compiler metadata (dmd -X).
  df check [module_or_path] [--lint-only] [--all] [--json]
      Run GC-safety lint and targeted (or full library) unit tests.
  df help
      Show this help message.

Planned commands: scene (AI-2), shader (AI-3), sim (AI-4), live (AI-8).`
    );
}
