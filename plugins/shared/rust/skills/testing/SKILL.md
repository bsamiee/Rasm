---
name: testing
description: "Use when writing, fixing, strengthening, pruning, or grading Rust tests, covering assertions, flaky tests, tables, generated inputs, snapshots, doubles, suites, and mutation runs"
---

# [RUST_TESTING]

Covers Rust tests that `cargo nextest` runs, `cargo insta` checks, and `cargo mutants` grades:
- Use `code:test` for test design
- Use `rust:coding` for the code rules test code keeps

Tests use each crate below before a hand-written equivalent:

| [INDEX] | [FIELD]                | [CRATES]                                                |
| :-----: | :--------------------- | :------------------------------------------------------ |
|  [01]   | Runner                 | `cargo-nextest`                                         |
|  [02]   | Table-driven tests     | `rstest`                                                |
|  [03]   | Generated inputs       | `proptest`, `proptest-state-machine`, `proptest-derive` |
|  [04]   | Snapshots              | `insta`, `cargo-insta`, `insta-cmd`                     |
|  [05]   | Mutation               | `cargo-mutants`                                         |
|  [06]   | HTTP peers             | `wiremock`                                              |
|  [07]   | Services in containers | `testcontainers`, `testcontainers-modules`              |
|  [08]   | Controlled time        | `tokio` with `test-util`                                |
|  [09]   | Scripted byte peers    | `tokio-test`                                            |
|  [10]   | Folders                | `tempfile`                                              |
|  [11]   | Captured events        | `tracing-test`                                          |
|  [12]   | Diffs and tolerances   | `similar-asserts`, `approx`                             |
|  [13]   | Timed benchmarks       | `criterion`, `tango-bench`                              |
|  [14]   | Counted benchmarks     | `gungraun`, `perf-event2`                               |
|  [15]   | Custom harnesses       | `libtest-mimic`                                         |

[REFERENCES]:
- [01]-[GENERATED](references/generated.md): Properties and state-machine models
- [02]-[SNAPSHOTS](references/snapshots.md): Snapshot tests
- [03]-[BOUNDARIES](references/boundaries.md): Tests of code meeting an engine, a peer, a clock, or a log
- [04]-[SUITES](references/suites.md): Test packages, shared fixtures, and runner configuration
- [05]-[MUTATION](references/mutation.md): Mutation runs and their outcomes

Placeholders mean one thing each across these files: `<crate>` the crate under test, `<package>` the package holding its tests, `<target>` that package's test target, `<module>` a module of cases over one subject, `<function>` a test function, `<row>` an `rstest` row's name, `<test>` one test's whole name, `<source>` a production file, `<seconds>` a per-mutant timeout.

## [01]-[CYCLE]

Each test passes on the whole code and is seen red for its named reason on a break of it, once `code:test` fixed its source, partitions, and oracle:
1. Row: write one case of a partition the behavior's source states
2. Green: run `cargo nextest run -p <package> -E 'test(/^<module>::<function>(::|$)/)'`
3. Red: break the code at the row's partition, rerun, and read the assertion's left and right
4. Next: add the next row and read its run, keeping the row only for a partition no other row holds

`(::|$)` ends the filter at the function name, so it selects one test or every row of its table and skips functions whose names extend it. `no tests to run` (exit status 4) reads as a filter matching no name or a test file no `mod` line declares.

Breaks come from cargo-mutants or a hand edit:
- `cargo mutants --re '<mutant>'` with the test's filter applies one break per mutant, `<mutant>` a line `cargo mutants --list` prints
- Limits, calls, and argument orders the source states and no mutant changes take a hand edit of `<source>`, restored from a copy after its red run

Mutation runs follow a green `cargo nextest run -p <package>` under the shared `.cargo/mutants.toml`, and name `<crate>` beside the suite testing it:

```bash
cargo mutants --package <crate> --test-package <package> --baseline=skip --timeout <seconds> --file <source> -- -E 'test(/^<module>::<function>(::|$)/)'
```

`<seconds>` takes cargo-mutants' own rule (five times the suite's run, at least 20), and a run without `-- -E ..` tests the whole suite.

## [02]-[FAILURES]

Red tests reproduce alone before any edit through `cargo nextest run -p <package> -E 'test(=<test>)' --no-capture`, which prints the panic's location or the body's `Error:` value.

Flaky tests take a stress run as their red:
1. Alone: run `cargo nextest run -p <package> -E 'test(=<test>)' --stress-count <count>`, where one red run shows nondeterminism inside the test
2. Beside siblings: run the same with `-E 'binary_id(<package>::<target>)'`, where red only here shows an outside resource siblings share
3. Fix: move the uncontrolled input (a clock, a port, an iteration order, a shared object) to a parameter or a controlled double, as a retry hides it

## [03]-[TABLES]

`rstest` expands one function into a test per row, value, or file, each with a name nextest lists, filters, and reports alone.

### [03.1]-[ROWS]

`#[case::<row>]` rows feed the function's `#[case]` arguments in order:

```rust
#[rstest]
#[case::zero_bytes("0B", 0)]
#[case::one_kibibyte("1KiB", 1_024)]
#[case::bytes_past_a_kibibyte("1025B", 1_025)]
#[case::last_gibibyte_count_in_u64("17179869183GiB", 18_446_744_072_635_809_792)]
fn size_text_reads_as_its_bytes(#[case] text: &str, #[case] want: u64) -> Result<(), SizeError> {
    assert_eq!(parsed(text)?, want, "`{text}`");
    Ok(())
}

#[rstest]
#[case::empty("", SizeError::Empty)]
#[case::count_alone("12", SizeError::Unit { found: String::new() })]
#[case::decimal_unit("12KB", SizeError::Unit { found: "KB".to_owned() })]
#[case::unit_alone("KiB", SizeError::Count { text: "KiB".to_owned() })]
#[case::gibibyte_count_past_u64("17179869184GiB", SizeError::Overflow { text: "17179869184GiB".to_owned() })]
fn size_text_outside_the_grammar_is_refused_by_its_reason(#[case] text: &str, #[case] want: SizeError) {
    assert_eq!(parsed(text), Err(want), "`{text}`");
}
```

`parsed` reads a count and a binary unit into bytes, and `SizeError` names each refusal with the text it refused:
- Row names state the partition a row holds or the outside source fixing its expected value (`<rule>_per_<spec>`), in place of an index or input
- Tests read `<module>::<function>::case_<n>_<row>`, `<n>` counting from 1 zero-padded to the row count's width
- Attributes above a `#[case]` join that row alone, and attributes below the last row, the test attribute among them, join every row
- Columns sharing one value across most rows take `#[case(default(<expr>))]`, and a row takes it by writing `_` or omitting a trailing value
- `Option<T>` columns take `#[case(opt)]`, a row writing `T` for `Some` and `_` or nothing for `None`, as a written `None` fails to compile
- Rows naming a resource (a snapshot, a fixture file) read `#[context] context: rstest::Context`, its `description` holding `Some(<row>)`
- Columns whose parse is the act under test stay `&str`, as a literal converts through `FromStr` into other types and panics before the body
- Behavior columns state the change defining a partition: `fn(Record) -> Record` edits of a base row, `impl AsyncFn(&Path) -> io::Result<()>` setups
- Async functions under `#[rstest]` take an attribute whose path ends in `test` (`#[tokio::test]`) or `#[test_attr(<attr>)]`, or fail to compile

### [03.2]-[MATRICES]

`#[values]` crosses rows with every value, nested one module per argument in declaration order:

```rust
#[rstest]
#[case::one(1)]
#[case::three(3)]
#[case::last_gibibyte_count_in_u64(17_179_869_183)]
fn odd_count_in_any_unit_stays_in_that_unit(#[case] count: u64, #[values(Unit::B, Unit::KiB, Unit::MiB, Unit::GiB)] unit: Unit) -> Result<(), SizeError> {
    assert_eq!(Size::largest(parsed(&format!("{count}{unit}"))?), Size { count, unit }, "`{count}{unit}`");
    Ok(())
}
```

`Unit` is a `Copy` enum displaying as its suffix, `Size::largest` states bytes as a count in the largest unit dividing them, and each test reads like `odd_count_in_any_unit_stays_in_that_unit::case_2_three::unit_3_Unit__MiB`:
- Value segments read `<argument>_<n>_<expression>`, `<n>` zero-padded, the expression sanitized and cut to 64 characters or named by a doc comment
- Products cross inputs whose outcome follows one rule across every value, and a row whose outcome changes with the value joins a table of its own

Claims holding through each entry point of one operation (its blocking and async forms) take a driver column, dispatched in one `match`:

```rust
#[derive(Debug, Clone, Copy)]
enum Reader {
    Blocking,
    Tokio,
}

impl Reader {
    async fn size(self, line: &[u8]) -> Result<u64, ReadError> {
        match self {
            Self::Blocking => size_line(line),
            Self::Tokio => size_line_async(line).await,
        }
    }
}

#[rstest]
#[case::one_kibibyte(b"1KiB\n", 1_024)]
#[case::closed_before_its_newline(b"1KiB", 1_024)]
#[tokio::test]
async fn size_line_reads_as_its_bytes_through_each_reader(#[case] line: &[u8], #[case] want: u64, #[values(Reader::Blocking, Reader::Tokio)] reader: Reader) -> Result<(), ReadError> {
    assert_eq!(reader.size(line).await?, want, "{reader:?} reading `{}`", line.escape_ascii());
    Ok(())
}
```

`size_line` and `size_line_async` read one line of a `BufRead` and an `AsyncBufRead` through `parsed`, each refusing with `ReadError`.

Test shapes on the left rebuild into a table:

| [INDEX] | [FOUND]                                                                 | [REBUILD]                                             |
| :-----: | :---------------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Body asserting each partition in turn, name joining claims with `_and_` | `#[case::<row>]` per partition                        |
|  [02]   | Twin tests of one claim, bodies differing in one value or entry point   | One test, the difference a `#[case]` or driver column |
|  [03]   | Cases of a literal array run by a loop or adapter                       | `#[case::<row>]` rows                                 |

### [03.3]-[FILES]

`#[files("<glob>")]` runs one test per matching file, relative to `CARGO_MANIFEST_DIR` or to a `#[base_dir = "<dir>"]` written on the same argument:

```rust
#[rstest]
fn fixture_text_reads_as_the_bytes_beside_it(#[files("fixtures/sizes/*.size")] input: PathBuf) -> Result<(), Failure> {
    let file = input.with_extension("bytes");
    let want = fs_err::read_to_string(&file)?.trim_end().parse::<u64>().map_err(|source| Failure::Count { file, source })?;
    assert_eq!(parsed(fs_err::read_to_string(&input)?.trim_end())?, want, "{}", input.display());
    Ok(())
}
```

Tests read `input_<n>_fixtures_sizes_<name>`, the file's path under its base standing for the expression, with `_` for each `/` and `.`:
- Globs expand at compile time and fail the build on no match, so `build.rs` prints `cargo::rerun-if-changed=<fixture folder>` for new files to join
- Bodies reading contents alone take `#[mode = str]` or `#[mode = bytes]`, rebuilt as an embedded file changes, and one reading a path keeps `PathBuf`
- `#[exclude("<regex>")]` drops matching paths, dot-prefixed paths stay out unless `#[include_dot_files]`, and directories stay out unless `#[dirs]`

## [04]-[ASSERTIONS]

Bodies and helpers with a `?` step return `Result`, its error the one their steps meet or a test-local `Failure` where they meet more than one, and every other body returns `()`:

```rust
#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Size(#[from] SizeError),
    #[error("{file} holds no count")]
    Count { file: PathBuf, source: ParseIntError },
    #[error("{} sizes refused", .0.len())]
    Refusals(NEVec<SizeError>),
    #[error("{want} items wanted, found {found:?}")]
    Shape { want: usize, found: Vec<Item> },
}

impl From<NEVec<SizeError>> for Failure {
    fn from(refusals: NEVec<SizeError>) -> Self { Self::Refusals(refusals) }
}
```

- Variants hold their refused subject beside a foreign error lacking it (`Count`'s `file`), as a failing body prints `Error: <Debug>` with no line
- `thiserror::Error` reads each field, where a `Debug` derive alone leaves them unread under `dead_code`
- Errors collected whole take one variant and a `From` impl, as `#[from]` needs a source implementing `Error`, and plain `?` lifts them
- `Shape` holds the `Item` values found, as a count alone reports a wrong variant at the right length as no defect

Values a later step reads bind through `?` on one `Result`, and patterns no later step reads take `assert_matches!`, imported through `use core::assert_matches;`:

| [INDEX] | [SHAPE]        | [FORM]                                                                                                                |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Fixed length   | `let [first, last] = got.as_array::<2>().ok_or_else(\|\| Failure::Shape { want: 2, found: got.to_vec() })?;`          |
|  [02]   | Expected error | `let refusal = got.err().ok_or(<variant>)?;`                                                                          |
|  [03]   | Variant        | `match &got[..] { [Item::Kept(path)] => Ok(path), other => Err(Failure::Shape { want: 1, found: other.to_vec() }) }?` |
|  [04]   | Unread pattern | `assert_matches!(&got[..], [Item::Kept(_)], "<inputs>")`                                                              |

Each fact takes the assertion that prints it whole, its message interpolating the case's inputs:

| [INDEX] | [FACT]              | [FORM]                                                                                           |
| :-----: | :------------------ | :----------------------------------------------------------------------------------------------- |
|  [01]   | Value               | `assert_eq!(got, want, "<inputs>")` over the whole record or `Result`                            |
|  [02]   | Facts of one act    | `assert_eq!((status, stdout), (Some(0), want), "<inputs>")`                                      |
|  [03]   | Variant in part     | `assert_matches!(got, Err(Error::Http(error)) if error.status() == <status>, "<inputs>")`        |
|  [04]   | Unordered result    | `BTreeSet` equality, `Itertools::counts` for a multiset                                          |
|  [05]   | Large value         | `similar_asserts::assert_eq!`, printing a line diff                                              |
|  [06]   | Float               | `assert_abs_diff_eq!` for a stated epsilon or a value near zero, `assert_relative_eq!` otherwise |
|  [07]   | Floats of one value | `assert_abs_diff_eq!([got.x, got.y], [want.x, want.y], epsilon = <tolerance>)` over every field  |
|  [08]   | Generated case      | `prop_assert_eq!(got, want, "<inputs>")`                                                         |

- Expected text of many lines is one formatted value (`format!("{dir}\n{dir}\n")`) compared whole
- Checks differing by case are one `match` computing the expected bound, then one assertion
- Tolerances derive from the operation's stated tolerance and the measure it acts on (`TOLERANCE * perimeter`), as a hand-picked epsilon fits one size

Domain assertions take `#[track_caller]`, and a failure points at the calling test's line:

```rust
#[track_caller]
fn assert_refusals(texts: &[&str], want: &[SizeError]) {
    assert_eq!(refused(texts.iter().copied()).counts(), want.iter().cloned().counts(), "refusals of {texts:?}");
}
```

`refused` yields the refusal of each text that fails to parse, and `Itertools::counts` compares refusals as a multiset.

Assertions rebuild each form on the left, as it hides what broke:

| [INDEX] | [FOUND]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `assert!` or `prop_assert!` over `==`, `is_*`, `matches!`, `&&` | `assert_eq!`, `prop_assert_eq!`, `assert_matches!`, facts as one tuple |
|  [02]   | `.contains("<word>")` on rendered error text                    | Variant and fields of the typed error                                  |
|  [03]   | `to_string()` of a value whose text is no product               | Value compared whole                                                   |
|  [04]   | `json["<key>"]` of a `serde_json::Value`                        | Record decoded into its `Deserialize` type, compared whole             |
|  [05]   | Assertion in an iterator, stream, or join closure               | One assertion over collected values, as an empty pass decides nothing  |
|  [06]   | `len() == len() && all(contains)`                               | Set or `counts` equality, as hand forms pass `[A, A]` against `[A, B]` |
|  [07]   | `if let`, `let .. else`, or `.ok()` against `Some` on a step    | `?`, or `assert_matches!` on the absent case                           |
|  [08]   | `unwrap`, `expect`, or `assert_ok!` on a step                   | `?` into the body's error                                              |
|  [09]   | `drop(<step>?)` or `let _: T =` over a step's answer            | `assert_eq!` on the answer                                             |
|  [10]   | One label variant per absent thing (`Missing::FirstPage`)       | One variant holding what the step wanted and found (`Shape`)           |
|  [11]   | `(got - want).abs() < epsilon`, an `f64::EPSILON` bound         | `approx` at a derived tolerance, `relative_eq!` in `prop_assert!`      |

## [05]-[SMELLS]

Each smell keeps its `code:test` meaning, the Rust sign below finds it, and its action sets what Editing does with it:

| [INDEX] | [KIND]          | [RUST_SIGN]                                                                                             | [ACTION]     |
| :-----: | :-------------- | :------------------------------------------------------------------------------------------------------ | :----------- |
|  [01]   | Tautological    | Expected value the code under test or its helper computes, or its text copied (a table, a script)       | Delete       |
|  [02]   | Vacuous         | Dropped result of a body's one step, a poll, or `timeout`, an unjoined handle, a file no `mod` declares | Delete       |
|  [03]   | Weak            | `is_some()`, `!is_empty()`, `len() == n`, or a substring as the one check of the claim a name states    | Delete       |
|  [04]   | Echo            | `assert_eq!(stub_answer, got)` with no call of crate code between                                       | Delete       |
|  [05]   | Blind negative  | `Err(_)`, `is_err()`, `#[should_panic]` with no `expected`, a wildcard over fields telling paths apart  | Delete       |
|  [06]   | Unreached       | Arrangement a break at its claimed branch leaves green, the input landing in another partition          | Delete       |
|  [07]   | Unlabelled pin  | Literal in `assert_eq!` recorded from a run outside snapshot review, over code with a source            | Delete       |
|  [08]   | Change detector | Assertion on a constant's value, an unqualified `Debug` text, or a variant's name as text               | Delete       |
|  [09]   | Dependency      | Vendor or crate fact no decision of the crate depends on                                                | Delete       |
|  [10]   | Type-proven     | Fact the compiler proves: a return type, a trait bound, a variant's existence                           | Delete       |
|  [11]   | Ignored         | `#[ignore]` no profile or task runs with `--run-ignored`                                                | Delete       |
|  [12]   | Coupled         | Order no contract states, an item made `pub` or `#[doc(hidden)]` for a test package                     | Rebuild      |
|  [13]   | Costly          | Real-clock wait where an in-memory peer fits, rounds repeating a partition a sibling holds              | Rebuild      |
|  [14]   | Flaky           | `sleep` deciding order, wall-clock bounds across processes, a port probed free, `HashMap` order         | Fix at cause |

Kept tests catch a mutant no other test catches or hold a partition their source states, and benchmark checks are tests under every kind above. Pins over code with no source stay as characterization, named for it, until that behavior is decided.

## [06]-[STRENGTHENING]

Rows from the source's partitions and limits come first, and each missed mutant's genre then names the case kind that catches it:

| [INDEX] | [CASE_KIND] | [FORM]                                                                                             |
| :-----: | :---------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | Partitions  | One `#[case::<row>]` per partition its source states                                               |
|  [02]   | Limits      | Rows on each side of every limit: `16_384` and `16_385`, a nanosecond around a deadline            |
|  [03]   | Refusals    | Every rule broken at once beside each rule kept nearest its limit                                  |
|  [04]   | Reference   | Conformance runner's cases as `#[case]` rows, brute force over small inputs as a property's oracle |
|  [05]   | Property    | `#[property_test]` beside the rows, draws shaped onto each limit                                   |
|  [06]   | Relation    | `prop_assert_eq!` between outputs of related inputs, in place of a pinned value                    |
|  [07]   | Inverse     | Answer drawn, input built from it, answer recovered (roots of a polynomial built from them)        |
|  [08]   | Model       | `prop_state_machine!` against a reference model's value                                            |
|  [09]   | Real engine | `testcontainers` suite against the engine whose answer is the behavior                             |

## [07]-[EDITING]

Editing, improving, or grading a suite runs in order, and a grade stops after step 4:
1. Run: `cargo nextest run -p <package>`, then the flaky stress run over its binary, where any red sends the suite through Failures first
2. Tally: one mutation run over `<crate>` with `-- --no-fail-fast`, its `caught.txt`, `missed.txt`, and per-test catch counts kept
3. Read: write one line per test holding its oracle source, partition, caught mutants, run time, and a Smells kind or none
4. Report: the lines of step 3, then the caught share per file, the missed list, the partitions no test holds, and each judgement no run settled
5. Delete: each test of a Delete kind with every mention (its fixture files, snapshot, nextest override, and each helper it alone read)
6. Rebuild: each Coupled or Costly test at an interface callers use, and each Flaky test's input through Failures, one test per step
7. Raise: each form of the Tables and Assertions tables and the table below to its rebuilt form
8. Replace: a new test from its source, seen red on a break, for each partition only a deleted test held, as a rewrite keeps its author's case list
9. Strengthen: each missed mutant through Strengthening, or its verdict from the mutation reference

Step 7 raises each form to the form beside it:

| [INDEX] | [FOUND]                     | [REBUILD]                                 |
| :-----: | :-------------------------- | :---------------------------------------- |
|  [01]   | Rows following one rule     | Same rows, `#[property_test]` beside them |
|  [02]   | `proptest!` block           | `#[property_test]`                        |
|  [03]   | Check repeated across tests | `#[track_caller]` assertion               |
