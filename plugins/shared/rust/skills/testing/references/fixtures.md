# [FIXTURES]

Shared test infrastructure sits once, in the narrowest place every reader reaches: a test module, a test package, or a support crate of the workspace.

## [01]-[RSTEST_FIXTURES]

`#[fixture]` functions return a value a test names by argument:
- `#[with(<expr>)]` binds the fixture's leading arguments in order, and `#[from(<function>)]` binds an argument of another name to that fixture
- `#[once]` builds into a static that is never dropped
- State built once for many tests comes from a nextest setup script, which has no teardown
- `#[timeout]` runs a sync test on a thread it never stops, and nextest's `slow-timeout` bounds every hang in its place
- Fixed values of plain data are `const` items (`const PROJECTION: Projection = ..`), and fixture functions build owned or interior-mutable state

## [02]-[FOLDERS]

`scoped` gives each test a folder no other test names, deleting it on a pass and keeping it, named in the failure, on a failure or panic:

```rust
#[derive(Debug, thiserror::Error)]
pub enum Scope {
    #[error(transparent)]
    Folder(#[from] std::io::Error),
    #[error("test failed, its folder kept at {}", kept.display())]
    Kept { kept: PathBuf },
}

pub async fn scoped<T: Termination>(within: &Path, test: impl AsyncFnOnce(&Path) -> T) -> Result<(), Scope> {
    let folder = tempfile::TempDir::new_in(within)?;
    match AssertUnwindSafe(async { test(folder.path()).await }).catch_unwind().await.map(Termination::report) {
        Ok(ExitCode::SUCCESS) => Ok(folder.close()?),
        _ => Err(Scope::Kept { kept: folder.keep() }),
    }
}
```

`scoped` sits in the workspace's support crate, `catch_unwind` comes from `futures::FutureExt`, and a test calls `scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| { .. })`:
- Folders sit in the target folder, outside the source tree a glob or a build reads
- Unix sockets need short paths, and on Unix their folder comes from `tempfile::Builder::new().prefix("<row>").tempdir_in("/tmp")`
- `assert_fs` keys `into_persistent_if` on a flag and `test-context` passes teardown no outcome, where `scoped` decides from the verdict

## [03]-[FIXTURE_FILES]

Fixture folders hold each input beside its expected output (`<row>/<input>` beside `<row>/<expected>`), and tests read them through `include_str!` or a `#[files]` table.

## [04]-[PROCESSES]

Processes a test starts run in its folder, isolated from the host:
- `Command::env_clear()` precedes `PATH` and each variable the case states, with `current_dir`, `HOME`, and `TMPDIR` inside the folder
- `tokio::process::Command::kill_on_drop(true)` ends an async child when its handle drops, and a `std::process::Child` takes `kill` and `wait`
- Harnesses signal and reap every process their test started before the verdict, as a child ignoring `slow-timeout`'s SIGTERM outlives the run
- Children with redirected stdout and stderr escape `leak-timeout`

## [05]-[SUPPORT_CRATES]

Helpers that modules of one test package share sit in one module of that package, and harnesses more than one package reads form one workspace crate:
- `[lib] test = false` and a `[[test]]` target holding the harness's own tests
- `[workspace.dependencies]` holds a `<support> = { path = "<folder>" }` row, `<folder>` outside every test package's folder
- `[dev-dependencies]` of each test package names `<support>`, the crate's name
- Mutation runs name the support crate in `--test-package` beside the suites whose code it serves
- Types a fixture binary and its tests share (arguments, answers) sit in the test package's `[lib]` with `test = false`, and both read one definition
