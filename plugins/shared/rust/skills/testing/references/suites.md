# [SUITES]

`cargo nextest` builds every test binary of a workspace, lists its tests, and runs each test in a process of its own under `.config/nextest.toml` at the workspace root. Doctests run under `cargo test --doc` alone, and a nextest run passes over a broken one.

## [01]-[TARGETS]

Test packages compile their cases into one `[[test]]` target, as each target links a binary of its own:
- Set the integration target path to a file named for its subject. Declare modules beside it. Cargo also discovers `tests/*.rs` and `tests/*/main.rs` by default
- `[[test]]` targets receive `CARGO_BIN_EXE_<bin>` and `CARGO_TARGET_TMPDIR`, which unit tests inside a library lack
- Second targets hold cases needing a binary of their own: a `#[global_allocator]`, which binds one per binary, or `harness = false`
- Features of `<crate>` unify across packages a plain `cargo nextest run` builds, so a second test package sets none of its own
- Each case starts the peer it needs. When Nx already builds a peer as a dependency, consume that artifact directly and leave the build out of nextest setup
- Use `rust:build` for manifests, catalog rows, and artifact dependencies of test packages and support crates

## [02]-[SUPPORT_CRATES]

Shared test infrastructure sits once, in the narrowest place every reader reaches: a test module, a test package, or a support crate of the workspace for harnesses more than one test package reads. Support crates hold their own tests in a `[[test]]` target and sit in a folder outside every reader's folder:
- Mutation runs over a support crate name it and each suite reading it in `--test-package`, as its `[[test]]` target misses mutants those suites catch

## [03]-[BINARIES]

Tests run a binary the way a person does, through its path:
- Binaries of a test's own package are `env!("CARGO_BIN_EXE_<bin>")`, built before the test target
- Peers a test runs as a process are `[[bin]]` targets of the test package with `test = false`, a flag per behavior (`--silent`, `--oversized`)
- Binaries of another package come through an artifact dependency, read as `env!("CARGO_BIN_FILE_<DEPENDENCY>_<bin>")`
- `<DEPENDENCY>` is the dependency's name uppercased with underscores for dashes, and `<bin>` keeps its spelling
- `CARGO_BIN_FILE_<DEPENDENCY>` with no suffix exists only where the bin name equals the dependency's package name
- Artifact variables are read through `env!` at compile time, as nextest's runtime environment holds none of them

## [04]-[HARNESSES]

`harness = false` targets run their own `main`:
- `libtest-mimic` builds one `Trial` per case discovered at run time (a corpus file, a fixture binary), each one nextest lists and reports alone
- Nextest runs the binary once per trial as `<test> --exact`, so a harness builds that one trial in place of discovering every case

Harnesses checking a tool's output against expectations written in fixtures (annotated diagnostics, expected renders) match both ways, each expectation consuming one output and each output one expectation, then fail once with every problem:

| [INDEX] | [PROBLEM]  | [HELD]                                                             |
| :-----: | :--------- | :----------------------------------------------------------------- |
|  [01]   | Missing    | Fixture path and the expectation no output meets                   |
|  [02]   | Unexpected | Fixture path and the output no expectation names                   |
|  [03]   | Unfired    | Subject (a lint, a rule) no fixture output exercises               |
|  [04]   | Silenced   | Fixture path and the subject it disables while existing to test it |

- Problems are variants of one enum holding typed fields, and the failure lists each, as a stop at the first hides the rest
- Expectations naming more (a target, a wording) match first, as a looser one consuming the shared output leaves the stricter one missing
- Tool runs that end in their own errors or without their completion message fail before matching, as every expectation then reads missing

## [05]-[VALUES]

`const` items hold fixed plain data, and `#[fixture]` functions build what a `const` cannot hold (heap data, a parsed file, a started peer) as a value a test names by argument:

```rust
const NODE: Node = Node { width: 20.0, height: 10.0 };

#[fixture]
fn chain(#[default(4)] count: usize) -> StableDiGraph<Node, ()> {
    StableDiGraph::from_elements(iter::chain(iter::repeat_n(Element::Node { weight: NODE }, count), (1..count).map(|target| Element::Edge { source: target - 1, target, weight: () })))
}

#[rstest]
fn chain_lays_out_one_node_per_layer(#[with(8)] chain: StableDiGraph<Node, ()>) {
    assert_eq!(layers(&chain), chain.node_indices().map(|node| vec![node]).collect::<Vec<_>>(), "chain of {} nodes", chain.node_count());
}
```

`Node` is a `Clone` node weight of plain fields, and `layers` the layering pass under test, returning each layer's nodes:
- `#[with(<expr>)]` binds the fixture's leading arguments in order over each `#[default(<expr>)]`
- `#[from(<function>)]` binds an argument of another name to the fixture `<function>` names
- Fixtures are one constructor over an element iterator (`collect`, `from_elements`), in place of a `mut` value filled by statements
- Graphs with weighted nodes build through `from_elements`, as `from_edges` and `extend_with_edges` add each node as `N::default()`
- `#[once]` hands each test a `&T` from a static never dropped, so a value cleaning up in `Drop` (a `TempDir`, a container) leaves its resource behind

## [06]-[FOLDERS]

Give each case a `tempfile::TempDir`. Keep the guard alive until its last user exits.

- Integration tests create scratch space under `env!("CARGO_TARGET_TMPDIR")`. Cargo leaves cleanup to the caller
- Unix socket paths need room for a trailing NUL in `sun_path` (104 bytes on macOS, 108 on Linux). Use a short private directory under `/tmp`
- Close listeners and files, stop containers and reap child processes before calling `TempDir::close` so cleanup errors reach the test
- Early returns and unwinding drop the guard and preserve the original failure. Forced process termination skips destructors
- For diagnostics, retain the relevant output in the runner's report and release the working directory

## [07]-[FIXTURE_FILES]

Fixture folders hold each input beside its expected output under one stem (`<row>.<input>` beside `<row>.<expected>`), the expected file written from the input's source, as output recorded from a run belongs in a snapshot. Tests read one file through `include_str!` and a folder through a `#[files]` table.

## [08]-[PROCESSES]

One process per test decides what state a test can share:
- Statics, `OnceLock` values, and `#[once]` fixtures build once per test, and nothing built in one test reaches another
- In-process locks between tests order nothing, and process-global state (statics, environment, a global allocator) needs no test group
- `test-group` serves only tests holding one outside resource (a fixed port, a device, a fixed file), capping how many run at once
- `threads-required = "num-test-threads"` runs a test alone
- Process environment stays unchanged inside a test, and a value a test sets reaches code as a parameter or a child `Command`'s `env`

Processes a test starts run in its folder, isolated from the host:
- `Command::env_clear()` comes first, then `PATH` and each variable the case states, with `current_dir`, `HOME`, and `TMPDIR` inside the folder
- Await child exit before the verdict. Tokio's `kill_on_drop(true)` requests termination when a dropped handle owns a running child
- Children ignoring SIGTERM outlive a test that exits on `slow-timeout`'s SIGTERM, as its SIGKILL follows only a test still running

## [09]-[CONFIGURATION]

Profiles state each limit once, and an override names the tests it changes with the cause of each raised limit in a comment beside it:

```toml
experimental = ["setup-scripts"]

[scripts.setup.<script>]
command        = "<command>"
capture-stdout = true
capture-stderr = true

[profile.default]
fail-fast      = false
failure-output = "immediate-final"
leak-timeout   = { period = "200ms", result = "fail" }
slow-timeout   = { period = "60s", terminate-after = 3 }

[[profile.default.scripts]]
filter = "package(<package>) and test(/^<module>::/)"
setup  = "<script>"

[[profile.default.overrides]]
filter       = "package(<package>) and test(/^<module>::/)"
slow-timeout = { period = "120s", terminate-after = 4 }
test-group   = "<group>"

[test-groups]
<group> = { max-threads = 1 }
```

`<script>` prepares state the matched tests share (a build, a generated database), `<command>` runs it, and `<group>` is an outside resource its tests hold while running:
- Setup scripts run once before the tests their filter matches, in place of a group serializing tests that each prepare the state
- Setup scripts write their state under the target folder, as scripts run no teardown
- Scripts pass variables to the tests their filter matches as `<name>=<value>` lines written to `$NEXTEST_ENV`
- `capture-stdout` keeps script output off the stdout `--message-format` writes to, printing it when the script fails
- `-P <profile>` runs a named profile, which reads each key it leaves unset along its `inherits` chain, ending at `default`
- Profiles other than `default` exist for a command passing `-P <profile>` (a CI step, a mutation run)
- `fail-fast = false` runs every test after a failure, and a log then lists each failing test
- Hangs end at `slow-timeout`, as `rstest`'s `#[timeout]` states a second limit per test and leaves a sync body running on a thread it never stops
- `slow-timeout` with `terminate-after` sends a hung test's process group SIGTERM, then SIGKILL once `grace-period` passes with the test still running
- `leak-timeout` with `result = "fail"` fails a test whose child outlives it holding its output, and a child with redirected output escapes it
- Filters name tests by `package()`, `binary_id(<package>::<target>)`, and `test()` over the whole test name
- Filters naming an absent package or binary refuse the configuration with exit status 96, and the same filter in `-E` exits 94
