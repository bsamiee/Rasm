---
name: rust-testing
description: "Use when writing or reviewing Rust tests, covering observable behavior, compiler diagnostics, cancellation, concurrency, generated inputs, fixtures, snapshots, and mutation testing"
---

# [RUST_TESTING]

Covers Rust tests that `cargo nextest` runs, `cargo insta` checks, and `cargo mutants` grades:
- Use `code:test` for test design
- Use `code:benchmark` for benchmarks
- Use `rust:rust-coding` for the code rules test code keeps

[REFERENCES]:
- [01]-[GENERATED](references/generated.md): Derive valid inputs and compare operation sequences with a model
- [02]-[SNAPSHOTS](references/snapshots.md): Compare rendered output and review changes
- [03]-[BOUNDARIES](references/boundaries.md): Drive a real engine, peer, clock, or log
- [04]-[SUITES](references/suites.md): Place test targets and isolate their fixtures
- [05]-[MUTATION](references/mutation.md): Choose a mutation and interpret its outcome
- [06]-[EXECUTION](references/execution.md): Exercise caller-side type restrictions, suspension, thread schedules, or unsafe internals

## [01]-[CONTRACTS]

Start with one caller-visible claim and the smallest input that distinguishes the wanted behavior from the defect. Get a failing case through the operation callers use and read the failure for the value, error, effect, or diagnostic the case names. Supply the smallest behavior change that makes it pass, then simplify production and test code while preserving the claim.

- Take the expected result from a protocol rule, an independently worked example, a model, or a recorded artifact the caller consumes. A fixture built with the operation under test inherits its mistakes
- For a refusal, assert the typed reason and any state or resource the operation promises to preserve. Use the ability to read the old value, reuse a handle, or reopen a resource as the witness
- Move a scenario to the narrowest public operation that owns it. A type prohibition belongs in a compile-fail case when it is a meaningful caller contract. A foreign engine's answer belongs at that engine
- When a passing case's sensitivity is in question, choose a mutation that changes its claim and inspect which assertion fails

### [01.1]-[RUNS]

Package `<package>` holds the tests of `<crate>` in its test target `<target>`, `<module>::<function>` is a test function there, and `<test>` one test's whole name, its row included:

```bash
cargo nextest run -p <package> -E 'test(/^<module>::<function>(::|$)/)'                   # One function, every row of its table
cargo nextest run -p <package> -E 'test(=<test>)' --no-capture                            # One test, its output live
cargo nextest run -p <package> -E 'test(=<test>)' --stress-count <count>                  # One test repeated alone
cargo nextest run -p <package> -E 'binary_id(<package>::<target>)' --stress-count <count> # Whole target repeated
cargo mutants --test-tool nextest --package <crate> --test-package <package> --baseline=skip --timeout <seconds> --file <source> --re '<mutant>' -- -E 'test(/^<module>::<function>(::|$)/)'
```

- `(::|$)` ends a filter at the function name, as an open pattern also selects functions whose names extend it
- `no tests to run` (exit status 4) means a filter matching no name or a test file no `mod` line declares
- Use `--no-capture` to inspect a failure's panic location or `Error:` value. Read the failure before changing the implementation
- A failure repeated alone points to nondeterminism inside the case or in an external dependency. A failure that needs neighboring tests or load directs the search to shared resources and timing assumptions

Tests of code that already passes take their red from a break cargo-mutants applies or a hand edit:
- `<mutant>` is a line `cargo mutants --list --file <source>` prints, its regex metacharacters escaped, and each run applies one break per mutant
- Runs without `--re` break `<source>` at every mutant, and runs without `-- -E ..` test each mutant against the whole suite
- `--baseline=skip` follows a green suite run and takes `<seconds>` from it (5 times its duration, at least 20), as no baseline sets a timeout
- Set `--no-tests=warn` for nextest via cargo-mutants configuration or the arguments after `--`. An empty selection must not count as a caught mutant
- For a limit, call, or argument order outside the mutation tool's operators, change that expression in place and restore its exact previous form after the run

## [02]-[TABLES]

`rstest` expands one function into a test per row, value, or file, each with a name nextest lists, filters, and reports alone.

### [02.1]-[ROWS]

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

### [02.2]-[MATRICES]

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

Cross a shared expectation with the entry points that promise it. Each function value supplies one reader.

```rust
#[rstest]
#[case::one_kibibyte(b"1KiB\n", 1_024)]
#[case::closed_before_its_newline(b"1KiB", 1_024)]
#[tokio::test]
async fn size_line_reads_as_its_bytes(
    #[case] line: &[u8],
    #[case] want: u64,
    #[values(async |line: &[u8]| size_line(line), async |line: &[u8]| size_line_async(line).await)]
    read: impl AsyncFn(&[u8]) -> Result<u64, ReadError>,
) -> Result<(), ReadError> {
    assert_eq!(read(line).await?, want, "reading `{}`", line.escape_ascii());
    Ok(())
}
```

`size_line` and `size_line_async` read one line of a `BufRead` and an `AsyncBufRead` through `parsed`, each refusing with `ReadError`.

Rows replace a body asserting each partition in turn and a loop or adapter over a literal array, where the first failure hides the rest, and twin tests differing in one value or entry point.

### [02.3]-[FILES]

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

## [03]-[ASSERTIONS]

Bodies and helpers with a `?` step return `Result`, its error the one their steps meet or a test-local `Failure` where they meet more than one, and every other body returns `()`:

```rust
#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Size(SizeError),
    #[display("{} holds no count", file.display())]
    Count { file: PathBuf, source: ParseIntError },
    #[display("{} sizes refused", _0.len())]
    Refusals(#[error(not(source))] NEVec<SizeError>),
    #[display("{want} items wanted, found {found:?}")]
    Shape { want: usize, found: Vec<Item> },
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}
```

- Variants hold their refused subject beside a foreign error lacking it (`Count`'s `file`), as a failing body prints `Error: <Debug>` with no line
- `derive_more::From` lifts each distinct input through `?`. Construct a variant explicitly when several variants carry the same cause
- `derive_more::Error` takes a single tuple field as the source. Mark a collection or location as data with `#[error(not(source))]`
- `Shape` holds the values found. Counts alone can match when a variant differs
- For absence alone, `value.ok_or(Location::caller())?` records the expression in a body returning `Result<_, Failure>`. Use `#[track_caller]` on shared assertions

Values a later step reads bind through `?` on one `Result`, and patterns no later step reads take `assert_matches!`, imported through `use core::assert_matches;`:

| [INDEX] | [SHAPE]        | [FORM]                                                                                                                |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Fixed length   | `let [first, last] = got.as_array::<2>().ok_or_else(\|\| Failure::Shape { want: 2, found: got.to_vec() })?;`          |
|  [02]   | Expected error | `let refusal = got.err().ok_or(<variant>)?;`                                                                          |
|  [03]   | Variant        | `match &got[..] { [Item::Kept(path)] => Ok(path), other => Err(Failure::Shape { want: 1, found: other.to_vec() }) }?` |
|  [04]   | Unread pattern | `assert_matches!(&got[..], [Item::Kept(_)], "<inputs>")`                                                              |

Each fact takes the assertion that prints it whole, its message interpolating the case's inputs:

| [INDEX] | [FACT]           | [FORM]                                                                                           |
| :-----: | :--------------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | Value            | `assert_eq!(got, want, "<inputs>")` over the whole record or `Result`                            |
|  [02]   | Facts of one act | `assert_eq!((status, stdout), (Some(0), want), "<inputs>")`                                      |
|  [03]   | Variant in part  | `assert_matches!(got, Err(Error::Http(error)) if error.status() == <status>, "<inputs>")`        |
|  [04]   | Unordered result | `BTreeSet` equality, `Itertools::counts` for a multiset                                          |
|  [05]   | Large value      | `similar_asserts::assert_eq!`, printing a line diff                                              |
|  [06]   | Float            | `assert_abs_diff_eq!` for a stated epsilon or a value near zero, `assert_relative_eq!` otherwise |
|  [07]   | Record of floats | `assert_abs_diff_eq!([got.x, got.y], [want.x, want.y], epsilon = <tolerance>)` over every field  |
|  [08]   | Generated case   | `prop_assert_eq!(got, want, "<inputs>")`, `prop_assert!(relative_eq!(..))` for floats            |

- Expected text of many lines is one formatted value (`format!("{dir}\n{dir}\n")`) compared whole
- Put each expected bound in its case. Cases with distinct assertions exercise separate claims and take separate test functions
- Tolerances derive from the operation's stated tolerance and the measure it acts on (`TOLERANCE * perimeter`), as a hand-picked epsilon fits one size

Domain assertions take `#[track_caller]`, and a failure points at the calling test's line:

```rust
#[track_caller]
fn assert_refusals(texts: &[&str], want: &[SizeError]) {
    assert_eq!(refused(texts.iter().copied()).counts(), want.iter().cloned().counts(), "refusals of {texts:?}");
}
```

`refused` yields the refusal of each text that fails to parse, and `Itertools::counts` compares refusals as a multiset.

Forms on the left hide what broke, and each rebuilds to the form beside it:

| [INDEX] | [FOUND]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `assert!` or `prop_assert!` over `==`, `is_*`, `matches!`, `&&` | `assert_eq!`, `prop_assert_eq!`, `assert_matches!`, facts as one tuple |
|  [02]   | `.contains("<word>")` on rendered error text                    | Variant and fields of the typed error                                  |
|  [03]   | `to_string()` of a value whose text is no product               | Value compared whole                                                   |
|  [04]   | `json["<key>"]` of a `serde_json::Value`                        | Record decoded into its `Deserialize` type, compared whole             |
|  [05]   | Assertion in an iterator, stream, or join closure               | One assertion over collected values, as an empty pass decides nothing  |
|  [06]   | `len() == len() && all(contains)`                               | Set or `counts` equality, as hand forms pass `[A, A]` against `[A, B]` |
|  [07]   | `unwrap`, `expect`, `if let`, or `let .. else` on a step        | `?` into the body's error, `assert_matches!` on an absent case         |
|  [08]   | `drop(<step>?)` or `let _: T =` over a step's answer            | `assert_eq!` on the answer                                             |
|  [09]   | One label variant per absent thing (`Missing::FirstPage`)       | One variant holding what the step wanted and found (`Shape`)           |
|  [10]   | `(got - want).abs() < epsilon`, an `f64::EPSILON` bound         | `approx` at a derived tolerance                                        |

## [04]-[COUNTED_WORK]

Tests count the work an algorithm promises (comparisons, requests, loads) against a bound computed from its input:

```rust
#[rstest]
#[case::empty(0)]
#[case::one_size(1)]
#[case::power_of_two(1_024)]
#[case::one_past_a_power_of_two(1_025)]
fn insertion_point_takes_one_comparison_per_halving(#[case] len: u64) {
    let sizes = (0..len).collect::<Vec<_>>();
    let bound = len.bit_width();
    let worst = (0..=len)
        .map(|probe| {
            let compared = Cell::new(0_u32);
            _ = insertion(&sizes, |size| {
                compared.update(|count| count + 1);
                *size < probe
            });
            compared.get()
        })
        .fold(0, u32::max);
    assert!(worst <= bound, "{worst} comparisons over {len} sizes, {bound} allowed");
}
```

`insertion` is a binary search that splits its candidate range in half after each comparison. Searching `len` elements distinguishes `len + 1` insertion positions. The worst-case bound is `ceil(log2(len + 1))`, which equals `len.bit_width()` even for an empty input. Probe every position to expose paths that take more comparisons.

- Passed closures count in a captured `Cell`, or an `AtomicUsize` across threads, and code bounded by `Ord` takes an element whose `cmp` counts
- Exact promises take `assert_eq!` on the count: one load per distinct key, and zero calls after a refusal that runs first
- Count in a dedicated `#[global_allocator]` target over `System`. Propagate the measured result before comparing the tally
- Warm a shared worker pool before measuring steady state. Measure startup separately when it forms part of the contract
- Thread-local counters observe one thread's allocator calls. For work spread across threads, isolate the process and count through worker completion

## [05]-[SMELLS]

Kinds of `code:test` show in Rust by these signs, and a deleted test's partitions return as tests written from their source, as a rewrite keeps its author's case list:

| [INDEX] | [RUST_SIGN]                                                                                            | [KIND]          | [ACTION] |
| :-----: | :----------------------------------------------------------------------------------------------------- | :-------------- | :------- |
|  [01]   | Dropped `Result` of a body's one step, a poll, or `timeout`, an unjoined handle                        | Vacuous         | Replace  |
|  [02]   | `is_some()`, `!is_empty()`, `len() == n`, or a substring as the one check of the claim a name states   | Weak            | Rebuild  |
|  [03]   | `Err(_)`, `is_err()`, `#[should_panic]` with no `expected`, a wildcard over fields telling paths apart | Blind negative  | Rebuild  |
|  [04]   | Assertion on a constant's value, an unqualified `Debug` text, or a variant's name as text              | Change detector | Delete   |
|  [05]   | Runtime assertion for a property the compiler already requires on that path                           | Type-proven     | Delete   |
|  [06]   | `#[ignore]` no profile or task runs with `--run-ignored`                                               | Ignored         | Rebuild  |
|  [07]   | Item made `pub` or `#[doc(hidden)]` for a test package                                                 | Coupled         | Rebuild  |
|  [08]   | Real-clock wait where an in-memory peer under a paused clock fits                                      | Costly          | Rebuild  |
|  [09]   | `sleep` deciding order, a port probed free and bound again, `HashMap` order                            | Flaky           | Rebuild  |

## [06]-[EDITING]

1. Establish the current outcome for the affected scope. Stress a nondeterministic case alone and alongside the target that exposes it. Fix the cause of a failing baseline before using mutation results
2. Judge each case by its oracle, the partition it exercises, and the faults it can distinguish. When grading a suite by mutation, collect all test failures per mutant with `-- --no-fail-fast`
3. Remove cases duplicating a claim and their unused fixtures, snapshots, and overrides. Rebuild weak cases at the exact value, refusal, or effect, and run ignored cases under a profile that owns their requirements
4. Isolate clocks, peers, and other uncontrolled observations at their boundary. Reuse a table where only the data changes. Write a case from its source for an uncovered partition or a missed mutant that changes the contract
