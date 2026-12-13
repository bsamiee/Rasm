# [SNAPSHOTS]

`insta` compares rendered output with a `.snap` file or an inline literal a person accepted, `cargo insta` runs and reviews them, and `insta-cmd` records a process run whole.

## [01]-[ASSERTIONS]

Assertions name their snapshot and bind settings rewriting text the test cannot fix:

```rust
const SIZE: &str = env!("CARGO_BIN_FILE_SIZE_size");

#[tokio::test]
async fn unreadable_size_file_exits_66_naming_its_path() -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| {
        insta::with_settings!({ filters => vec![(r"(cannot read \S+): .+", "$1: [os error]")] }, {
            assert_cmd_snapshot!("unreadable-size-file", Command::new(SIZE).env_clear().current_dir(folder).args(["--file", "absent.size"]));
        });
    })
    .await
}
```

`SIZE` is the binary an artifact dependency builds, `scoped` the support crate's test folder, and the body of the accepted `snapshots/<target>__<module>__unreadable-size-file.snap` reads:

```text
success: false
exit_code: 66
----- stdout -----

----- stderr -----
error: cannot read absent.size: [os error]
```

- `assert_snapshot!` takes `Display` text and `assert_json_snapshot!` (feature `json`) a `Serialize` value, each with its name before the value
- Inline snapshots take no name, `assert_snapshot!(<value>, @"<literal>")`, and a leading name there is snapshotted as the value
- Snapshots write `snapshots/<target>__<module>__<name>.snap` beside the asserting file, the module path keeping apart modules sharing that folder
- Unnamed assertions take their function's name less a `test_` prefix, `-2` onward for later assertions in one process
- `rstest` tests of one function share its name and nextest restarts the count per process, so each takes a column or `context.description` as name
- Inputs a test controls stay fixed at their source: a working folder and relative paths, an instant passed as a parameter, a seed
- `filters` (feature `filters`) rewrite text a test cannot fix (an OS error's wording, a run's folder) by regex in every text snapshot
- Redactions (feature `redactions`) replace fields of serde snapshots by selector, `assert_json_snapshot!("quota-body", body, { ".id" => "[id]" })`
- `sort_maps => true` orders `HashMap` keys in serde snapshots, whose iteration order changes between processes
- `insta-cmd` writes program file name, arguments, `Command::env` pairs, and stdin into header `info`, which `require_full_match` alone compares
- Folders in `info` take a redaction bound around the assertion (`.env.HOME`), as filters skip `info` and each accept commits it
- Settings bind to the current thread, and an async body takes them through `Settings::bind_async`

Each form on the left hides a defect or pins a value a source states:

| [INDEX] | [FOUND]                                             | [REBUILD]                                                                      |
| :-----: | :-------------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | `.replace(<path>, ..)` on a snapshot value          | Whole value, `filters` `&str` pair from a bound `regex::escape(<path>)`        |
|  [02]   | `prepend_module_to_snapshot => false` at call sites | Default names, unique across modules sharing one `snapshots/` folder           |
|  [03]   | Typed assertion and snapshot over one value         | `assert_eq!` for a fact a source states, snapshot for rendered text as product |
|  [04]   | One transcript `.snap` per variant of a run         | `assert_eq!` on facts each variant's source states, one `#[case]` per variant  |

## [02]-[CHECK]

`.config/insta.yaml` at the workspace root holds the choices every run shares:

```yaml
behavior:
    update: "no"
test:
    runner: nextest
    unreferenced: reject
    disable_nextest_doctest: true
```

Checks before merge run every test and every snapshot through nextest:

```bash
cargo insta test --workspace --check
```

- `update: "no"` keeps plain runs from writing `.snap.new` or `.pending-snap` files, and `cargo insta test` sets `INSTA_UPDATE` to collect them
- `runner: nextest` replaces `cargo test`, and `disable_nextest_doctest` drops the `cargo test --doc` pass `cargo insta test` adds after nextest
- `--check` fails each changed or missing snapshot, where a run without it passes each mismatch and exits 1 with snapshots to review
- `unreferenced: reject` fails a passing run on each `.snap` no assertion reached, a skipped test (doctest, `#[ignore]`, filter) leaving its own
- Arguments after `--` reach nextest's test-binary slot, where a substring selects tests and an `-E` filterset fails
- Snapshots of a value every source edit moves (a line-count ratchet) catch every mutant, and mutation runs drop their tests by `-E` filterset

## [03]-[REVIEW]

New and changed snapshots are written as `.snap.new` files and `.pending-snap` entries, accepted one at a time:
1. Run `cargo insta test`, which writes each pending snapshot
2. Run `cargo insta pending-snapshots`, which lists each by `.snap` path, or by `file:line` for an inline snapshot
3. Run `cargo insta review --snapshot <path>`, `<path>` as step 2 prints it, which prints the old and new value when no terminal is attached
4. Read the new value against its input, where a value it does not state (`59.99999999999999` for 60°) sends the fix to code and the run to step 1
5. Run `cargo insta accept --snapshot <path>` or `reject`
