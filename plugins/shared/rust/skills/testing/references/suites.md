# [SUITES]

Test packages hold a workspace's tests, and `cargo nextest` builds every test binary, lists its tests, and runs each test in a process of its own, reading `.config/nextest.toml` at the workspace root. Doctests run under `cargo test --doc` alone, and a nextest run passes over a broken one.

## [01]-[PACKAGES]

Tests reach code where its callers do, and each package compiles its tests into one binary:

| [INDEX] | [SUBJECT]             | [PLACE]                                                     |
| :-----: | :-------------------- | :---------------------------------------------------------- |
|  [01]   | Crates of a workspace | Test package, members as dev-dependencies                   |
|  [02]   | Lone crate            | `tests/<crate>/main.rs` of that crate, a module per subject |
|  [03]   | Built binary          | Test package holding it through an artifact dependency      |
|  [04]   | Real services         | Package of its own outside nextest's default filter         |

`<package>` holds the tests of `<crate>`, its `[lib]` the types a fixture binary and its tests share, and `<support>` the workspace's support crate. Use `rust:build` for the suite package manifest:
- Cargo links each `tests/*.rs` and `tests/*/main.rs` as a crate of its own, and one `[[test]]` target holds every `mod <module>;` line
- `[[test]]` targets receive `CARGO_BIN_EXE_<bin>` and `CARGO_TARGET_TMPDIR`, which a library harness (`#![cfg(test)]` in `lib.rs`) lacks
- Second targets hold a case needing a crate attribute of its own (`#![feature(..)]`, a global allocator) or `harness = false`
- Second packages hold a feature set of their own

## [02]-[PROCESSES]

One process per test decides what state a test can share:
- Statics, `OnceLock` values, and `#[once]` fixtures build once per test, and nothing built in one test reaches another
- In-process locks between tests order nothing, and process-global state (statics, environment, a global allocator) needs no test group
- Test groups serialize only an outside resource tests hold while running (a port, a device, a fixed file)
- Process environment stays unchanged inside a test, and a value a test sets reaches code as a parameter or a child `Command`'s `env`

## [03]-[CONFIGURATION]

Profiles state each limit once, and an override names the tests it changes, the measured time behind a raised `slow-timeout` beside it:

```toml
experimental = ["setup-scripts"]

[scripts.setup.<script>]
command        = "<build>"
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

`<script>` is a build the matched tests share, `<build>` its command, and `<group>` an outside resource its tests hold while running:
- Setup scripts run once before the tests their filter matches, in place of a group serializing tests that each run the build
- Scripts pass variables to tests through `$NEXTEST_ENV`, and captured output stays off a machine-read stdout, printed when the script fails
- `default-filter` selects what a plain run takes, and `-E` intersects with it
- Cases needing a peer the workspace provides (conformance runners, fixture builds) run in the default profile
- `-P <profile>` runs a named profile, which inherits every other key of `default`, and each named profile has a runner passing it
- `fail-fast = false` runs every test after a failure, and a log then lists each failing test
- `leak-timeout` with `result = "fail"` fails a test whose child outlives it while holding its output
- `slow-timeout` with `terminate-after` sends a hung test's process group SIGTERM, and its process SIGKILL past the grace period
- Filters name tests by `package()`, `binary_id(<package>::<target>)`, and `test()` over the whole test name
- Filters naming an absent package or binary refuse the configuration with exit status 96, and the same filter in `-E` exits 94
- `test-group` caps how many tests sharing one resource run at once, and `threads-required = "num-test-threads"` runs a test alone

## [04]-[BINARIES]

Tests run a binary the way a person does, through its path:
- Binaries of a test's own package are `env!("CARGO_BIN_EXE_<bin>")`, built before the test target
- Peers a test runs as a process are `[[bin]]` targets of the test package with `test = false`, a flag per behavior (`--silent`, `--oversized`)
- Binaries of another package come through an artifact dependency, read as `env!("CARGO_BIN_FILE_<DEPENDENCY>_<bin>")`
- `<DEPENDENCY>` is the dependency's name uppercased with underscores for dashes, and `<bin>` keeps its spelling
- `CARGO_BIN_FILE_<DEPENDENCY>` with no suffix exists only where the bin name equals the dependency's package name
- `lib = true` keeps the dependency's library importable beside its binary
- Stable toolchains reach a binary through `CARGO_BIN_EXE_<bin>` alone, from tests inside the binary's own package
- Artifact variables reach `env!` at compile time under both runners, and the runtime environment holds them under `cargo test` alone
- Use `rust:build` for artifact dependency rows and their Cargo gate

## [05]-[HARNESSES]

`harness = false` targets run their own `main`:
- `libtest-mimic` builds one `Trial` per case discovered at run time (a corpus file, a fixture binary), each one nextest lists and reports alone
- `Trial::bench` prints `: bench`, which nextest's listing refuses, and a harness run under nextest registers `Trial::test` trials alone
- `criterion` benches take `[[bench]]` with `harness = false` and answer nextest's listing as `: benchmark`
