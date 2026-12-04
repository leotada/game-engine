/// Dawnforge unified quiet CLI (`df`).
module tools.df.main;

import std.stdio : stderr, writeln, writefln;
import tools.df.api_index : runApiCommand;
import tools.df.asset_cmd : runAssetCommand;
import tools.df.check : runCheckCommand;
import tools.df.live_cmd : runLiveCommand;
import tools.df.scene_cmd : runSceneCommand;
import tools.df.shader_cmd : runShaderCommand;
import tools.df.sim_cmd : runSimCommand;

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
                return runSceneCommand(rest);
            case "shader":
                return runShaderCommand(rest);
            case "sim":
                return runSimCommand(rest);
            case "asset":
                return runAssetCommand(rest);
            case "live":
                return runLiveCommand(rest);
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
  df check [module_or_path] [--lint-only] [--golden-only] [--rule=<id>] [--all] [--json]
      Run automated guardrail lint (9 rules), unit tests, and (--all/--golden-only) Golden Examples.
  df scene <validate|fmt|schema> ...
      Validate, format, and inspect KDL *.dfscene scenes and reflection schema.
  df shader check [paths...] [-D <NAME>] [--json]
      Preprocess and validate WGSL shaders offline via headless WGPU.
  df sim [--scene=<path>] [--frames=<N>] [--inspect-at=<f0,f1>] [--shot-at=<f>] ...
      Run deterministic headless simulation with Textual World Oracle & contact sheets.
  df asset <presets|blender> ...
      List built-in OpenPBR/lighting/shape presets or run headless Blender scripts.
  df live [--sock=/tmp/dawnforge.sock] <inspect|shot|profile|pause|resume|step|set|quit>
      Control/inspect a running --ipc dev game process over a local Unix socket.
  df help
      Show this help message.`
    );
}
