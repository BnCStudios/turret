# turret

A small script engine for agents that call tools, written in Zig with no dependencies.

Agents usually call tools one at a time: every schema sits in the context, every result goes through the model, and a
slow job holds the session open or loses its place. Letting the model write code instead means running untrusted code.
turret takes a third way: the agent sends one short script, which can reach nothing but the tools you register, and
which can stop in the middle, be saved, and continue in another process.

An agent that sees 100 tools pays for 100 schemas in its context, and for a round trip per call. Here it sees three:
`discover` finds tools, `exec` runs a script that calls them, and `resume` continues a script that had to wait. The
schemas of all three take 1,884 bytes, no matter how many tools the host registers.

```js
let failed = ci.runs({ branch: "main" }).filter(r => r.status == "failed")
for r in failed { ci.retry({ id: r.id }) }
return { count: len(failed), ids: failed.map(r => r.id) }
```

- **Confined.** The virtual machine never calls the host. It stops with an event that says which tool it wants, and the
  host answers. There is no instruction for files, sockets, clocks or environment variables. Gas, memory, stack and call
  depth have hard limits.
- **Resumable.** Any tool may answer "not yet". The whole execution becomes a few hundred bytes, and another process
  can continue it in the middle of a loop or a recursion. Result, log and remaining gas are the same as if it had never
  stopped.
- **Wrong calls fail before anything runs.** Tool names, field names, required fields and literal types are checked
  when the script is compiled, and the message contains the closest name and the signature.
- **Secrets stay with the host.** Scripts hold opaque handles. They can pass one to a tool that accepts it, and do
  nothing else with it.

## Quick start

Needs Zig 0.17.1.

```sh
zig build                                   # zig-out/bin/turret serves 50 example tools over MCP on stdio
zig build test                              # all tests; add -Doptimize=ReleaseSafe for the optimized build
zig build check-wasm                        # the core for wasm32-freestanding
zig build check-guards                      # src/guards/ uses no I/O, clock or allocator
zig build audit                             # tests in Debug and ReleaseSafe, freestanding and consumer builds
zig build audit-map                         # prints the modules, build steps and entrypoints
zig build bench
```

To use it in your own project, add the package:

```sh
zig fetch --save https://github.com/William-BnCRocks/turret/archive/refs/tags/v0.1.0.tar.gz
```

Then import it in `build.zig`, where `exe` is your executable:

```zig
const turret = b.dependency("turret", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("turret", turret.module("turret"));
```

[examples/consumer_smoke](examples/consumer_smoke) is a complete project that does this. Your own tools are plain
structs:

```zig
const std = @import("std");
const turret = @import("turret");
const Call = turret.registry.Call;

const Git = struct {
    pub const docs = .{ .log = "List commits, newest first" };

    const Commit = struct { sha: []const u8, message: []const u8 };

    pub fn log(call: *Call, args: struct { limit: u32 = 10, branch: ?[]const u8 = null }) ![]const Commit {
        _ = .{ call, args };
        return &.{.{ .sha = "4f2a91c", .message = "Fix the parser" }};
    }
};

pub fn main(init: std.process.Init) !u8 {
    return turret.mcp.main(init, .{
        .name = "my-tools",
        .engine = .{ .gpa = init.gpa, .registry = .init(.{ .git = Git }) },
    });
}
```

The signature that agents see is derived from the types: `git.log({ limit?: int = 10, branch?: string|null }) ->
[{ sha: string, message: string }]`.

A tool that has to wait returns `Outcome(T)` with a wait key. `exec` then answers with a snapshot handle and the key,
and `resume` takes both plus the result. Start the server with `--state-dir DIR` to keep snapshots across restarts, and
with `--key-file FILE` to sign them.

## In a program of your own

A program that has other uses for stdin and stdout, or that serves HTTP, keeps a `turret.mcp.Server` instead of calling
`mcp.main`. `serve` connects it to any reader and writer, and `handle` answers one message, such as the body of a POST
request. It returns null for a notification, which needs no answer.

```zig
var server: turret.mcp.Server = .{ .engine = engine, .store = .{ .gpa = gpa }, .name = "my-tools", .version = "1.0.0" };
defer server.store.deinit();
const answer = try server.handle(arena, body);
```

- **Waits that end inside the host.** Set `Server.waiter` if the program itself finds out how a wait ends. `resume` then
  asks it instead of the client, which passes only the snapshot and the wait key. A snapshot is used up only once there
  is an answer.
- **Pictures and other binary results.** Point `Engine.blobs` to a `turret.blobs.Blobs`. A tool calls
  `call.attach("image/png", bytes)` and returns the name it gets. If the script returns that name, the answer has the
  picture as MCP content next to the JSON. A script that makes ten pictures and returns one sends one. Blobs live in
  memory, and the oldest go first.
- **Errors that a script can tell apart.** `return call.raise(error.Stale, "revision {d} is over", .{n})` sets both
  `code` and `message` of the error that `catch` gets.
- **Your own words.** `Server.instructions` and `Server.example` replace the text that clients see. The example should
  be a script that calls your tools.

## Guards

`Engine.guards` are asked in order before each tool call. The first denial wins: the tool does not run, and the script
gets an error that it can catch. A guard that fails with an error denies the call too, with the code `GuardFailed`. The
one exception is `OutOfMemory`: it ends the run and is returned to the host, and the tool does not run either. Without
guards, every registered tool may be called.

```zig
const Guard = turret.engine.Guard;

fn check(_: *anyopaque, _: std.mem.Allocator, attempt: Guard.Attempt) anyerror!Guard.Verdict {
    const url = attempt.args.get("url") orelse return .allow;
    if (url != .string) return error.UrlIsNotText;
    const verdict = turret.guards.tool_call.checkUrl(url.string, &.{"api.example.com"});
    return if (verdict.allowed()) .allow else .{ .deny = .{ .code = "UrlDenied", .message = @tagName(verdict) } };
}
// .engine = .{ ..., .guards = &.{.{ .context = &state, .check = check }} }
```

`turret.guards` has checks to build on: `tool_call` for tool names, URLs and paths, `rate_window`, `spend_cap` and
`json_depth`. They are pure functions. The host keeps their state and supplies the time.
[tests/guards.zig](tests/guards.zig) combines all of them.

- The checks read text. They do not resolve host names, follow redirects or symbolic links, or open anything, so a tool
  still has to do that safely.
- A guard is host code. It sees all arguments as the tool will get them, with secrets as handles. For an `int`, that is
  always `.int`, even if the script wrote `500.0` or `2.5 * 200`. An optional field is `.null` if the script passed
  null. A field that the script left out is missing, even if the tool has a default for it.
- Put guards that keep state, such as a rate limit or a budget, last. Those before a denial have already run, so a quota
  that they took is spent on a call that never happened. The same holds for the checks inside one guard.
- A script can catch a denial and try something else. To limit how often, count in the guard.
- A tool that a suspended script waits for has run already, so resuming does not ask the guards about it again.

## Language

```
script     = { statement }                          the value is `return`, or the last expression
statement  = ("let" | "const") name "=" expr        const cannot be assigned again
           | place ("=" | "+=" | "-=" | "*=" | "/=" | "%=") expr
           | "fn" name "(" names ")" block          usable before its definition
           | "if" expr block { "else" "if" expr block } [ "else" block ]
           | "while" expr block
           | "for" name [ "," name ] "in" expr block       value | index, value | key, value
           | "for" name "in" expr ( ".." | "..=" ) expr block
           | "try" block "catch" [ name ] block     name = { code, message, line }
           | "break" | "continue" | "return" [ expr ] | block | expr
block      = "{" { statement } "}"
expr       = expr "?" expr ":" expr
           | expr ( "??" | "||" | "&&" | "==" | "!=" | "<" | "<=" | ">" | ">=" | "+" | "-" | "*" | "/" | "%" ) expr
           | ( "-" | "!" ) expr
           | expr ( "." name | "?." name | "[" expr "]" | "(" [ exprs ] ")" )
           | name | number | string | "true" | "false" | "null"
           | "[" [ exprs ] "]" | "{" [ field { "," field } ] "}"
           | ( name | "(" names ")" ) "=>" ( expr | block ) | "fn" "(" names ")" block
field      = ( name | string ) ":" expr | name
string     = "..." | '...' | `text ${ expr }`
```

A statement ends at the end of the line or at `;`. Comments are `// ...`, `# ...` and `/* ... */`. Operators bind as in
the order above, loosest first; comparison, sum and product have the usual levels.

- **Types:** null, bool, number, string, list, record, function, secret. Lists and records are shared, not copied.
  `==` compares their contents.
- **Numbers** are exact 64-bit integers or floats, whichever fits: `6 / 2` is `3`, `7 / 2` is `3.5`. Overflow, division
  by zero and infinities are errors.
- **Conditions** must be bool. There is no truthiness and no conversion, except that `+` joins a string with a number.
- **Missing fields** are errors. `r?.k` gives null, and `r.k ?? d`, `r[key] ?? d` and `get(r, key, d)` give a default.
- **Tools** take one record: `ns.tool({ k: 1 })`.
- **Functions** can be written `f(x)` or `x.f()`: `len str num type to_json from_json floor ceil round abs sqrt min max sum
  keys values entries has get merge remove push pop contains index_of slice join split trim upper lower replace repeat
  starts_with ends_with sort reverse unique flat range log fail map filter reduce find any all sort_by group_by`.

Habits from other languages get an answer instead of a syntax error:

```
InvalidArguments at 1:19: `args` has no field `limt`; did you mean `limit`?
  1 | let c = git.log({ limt: 5 })
    |                   ^^^^
hint: git.log({ limit?: int = 10, author?: string|null }) -> [{ sha: string, author: string, message: string, files: [string] }]
```

## How it works

| File | Role |
| --- | --- |
| `lexer` `parser` `resolver` `compiler` | Source to bytecode, in one deterministic pass over a syntax tree |
| `bytecode` | 32-bit instructions, and the verifier that proves every jump, slot and stack access in range |
| `value` `vm` `library` | Pointer-free heap with a copying collector, the interpreter, the builtins |
| `snapshot` | Saves and restores a waiting machine |
| `invariants` | States what is true of a machine at rest, for tests and Debug builds |
| `registry` | Derives signatures, decoders and encoders from Zig functions; holds the secrets |
| `blobs` | Holds binary results, which scripts know only by name |
| `engine` `mcp` | Connects a machine with a registry, and asks the guards before each call; serves it as MCP over stdio |
| `guards/` | Pure checks of tool names, URLs, paths, rates, spending and JSON depth, for a host to use in its guards |

**A snapshot carries the source, not bytecode.** Resuming compiles it again and compares a hash of the program and of
the signatures it uses. A snapshot therefore cannot contain code that the compiler would not produce. Everything else in
it (heap, stack, frames, gas) is checked against what the verifier knows about the instruction the script stopped at.

**Restarts cannot be observed.** Saving compacts the heap, but the machine keeps counting the space as if it had not, so
collections, their gas, and out-of-memory errors happen at the same points either way.

**Library functions with callbacks are written in the language.** `map` and the like are compiled into a script that uses
them, so a callback can wait for a tool like any other code.

## Security

- The SHA-256 checksum finds damaged snapshots. It does not prove who made them. Someone who can write to the state
  directory can change the variables of a waiting script, so protect it, or use a key file.
- A handle works once. After a successful resume it is gone, so finished calls are not repeated. Two scripts in exactly
  the same state, with the same wait key, share one handle.
- As a second line of defence, the raw bytes of every stored secret are cut from tool results, errors and wait keys. An
  encoded form, such as Base64, is not recognized; a tool must not return one. A binary result with such bytes is
  refused.
- Tools run with the rights of the host. The limits cover the script, not what a tool does.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Measurements

From `zig build bench` on one core of a busy AMD Ryzen 9 3950X (Linux), so expect some variation:

| | |
| --- | --- |
| `tools/list` response with 50 tools | 1,884 bytes |
| Compile and run a script with 8 tool calls | 17.5 µs median, 40 µs p99 |
| Integer loop | 124 M gas/s |
| Recursive calls | 153 M gas/s |
| `map` and `filter` with callbacks | 153 M gas/s |
| String building and record updates | 77 M gas/s |
| Snapshot in the middle of a loop | 416 bytes, 170 of them the source |
| Save, recompile and restore it | 26 µs median |

One gas is about one instruction. The default limits are 1 M gas and 4 MiB of live data.

## License

[MIT](LICENSE)
