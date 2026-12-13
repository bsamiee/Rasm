# [MUTATION]

`cargo mutants` copies the workspace, applies one mutant at a time to the source, builds it, and runs the tests: a failing run catches the mutant, and a passing run misses it.

## [01]-[RUNS]

`.cargo/mutants.toml` holds the choices every run shares:

```toml
test_tool                  = "nextest"
gitignore                  = true
output                     = "<output>"
exclude_globs              = ["<tests>/**"]
additional_cargo_args      = ["--config", "build.warnings='allow'", "--config", "profile.test.debug='none'"]
additional_cargo_test_args = ["--profile", "mutants", "--no-tests=warn"]
```

`<output>` is the folder holding `mutants.out/`, and `<tests>` a folder holding test packages, benchmarks, and harnesses. `.config/nextest.toml` holds the `mutants` profile:

```toml
[profile.mutants]
fail-fast = { max-fail = 1, terminate = "immediate" }
```

- Libraries set `[lib] test = false`, so a run names each library and its suite: `cargo mutants --package <crate> --test-package <package>`
- Pairings come from `cargo metadata`, where each suite package lists its library among its dependencies
- `--test-package` narrows the tests a run takes for its baseline and every mutant
- Command-line flags override config scalars, and list keys (`exclude_globs`, `additional_cargo_args`) append
- `gitignore = true` keeps ignored trees (build and cache folders) out of each copy, and its default is off
- `exclude_globs` keeps the `[lib]` and `[[bin]]` targets of test packages out, as every library and binary target of a selected package takes mutants
- `build.warnings='allow'` keeps a workspace's `build.warnings = "deny"` from failing mutant builds over `warn`-level lints, while rustc's deny-by-default lints still mark a mutant unviable, and `debug='none'` shortens each build
- `cap_lints = true` passes `--cap-lints=warn` through `CARGO_ENCODED_RUSTFLAGS`, which replaces `build.rustflags`, so a workspace with lints at `warn` leaves it unset
- `--no-tests=warn` makes a mutant whose filtered run selects no test read as missed, where nextest's exit status 4 otherwise counts it as caught
- Profile `mutants` stops at a mutant's first failing test, and a run tallying every failing test passes `-- --no-fail-fast`
- Runs copy the tree and leave the source untouched, where `--in-place` edits the checkout

Scope flags select what a run mutates:

| [INDEX] | [SCOPE]              | [FORM]                                                            |
| :-----: | :------------------- | :---------------------------------------------------------------- |
|  [01]   | Files                | `--file <glob>`, `--exclude <glob>`, merged with config           |
|  [02]   | Changed lines        | `--in-diff <diff>`                                                |
|  [03]   | Mutant names         | `--re <regex>`, `--exclude-re <regex>` over names `--list` prints |
|  [04]   | Packages mutated     | `-p <package>`, `--workspace`                                     |
|  [05]   | Parallel copies      | `-j <jobs>`, `--shard <k>/<total>` with `<k>` from 0              |
|  [06]   | Last run's survivors | `--iterate`, skipping caught and unviable mutants                 |

- `-E` before `--` is `--exclude-re` and drops mutants, and `-E` after `--` is nextest's filterset selecting the tests each mutant runs
- `cargo mutants --list` with a run's flags prints the set it tests, and `--list --json` adds each mutant's genre, function, and span
- Struct field deletions join every run of their file whatever `--re` and `--exclude-re` state
- Integration test targets, `#[cfg(test)]` items, `#[test]` functions, `unsafe fn`, and every method named `new` take no mutants
- `--in-diff` exits 5 for a diff the tree no longer matches and 6 for an unreadable diff file
- `--in-diff` exits 0 with nothing tested for text that is no diff, a diff under `diff.noprefix`, or a diff touching no mutant

## [02]-[OPERATORS]

Each genre of mutant names the case that catches it:

| [INDEX] | [MUTANT]                                    | [CAUGHT_BY]                                          |
| :-----: | :------------------------------------------ | :--------------------------------------------------- |
|  [01]   | Body replaced by a value of its return type | Any assertion on a non-default output                |
|  [02]   | `<` to `<=`, `>=` to `<`                    | Rows at the limit and one past it                    |
|  [03]   | `&&` to `\|\|`, `\|\|` to `&&`              | One row per sub-condition deciding the outcome alone |
|  [04]   | `+` to `-` or `*`, `/` to `%` or `*`        | Hand-worked values from asymmetric inputs            |
|  [05]   | `==` to `!=`, `!` or unary `-` deleted      | Rows on each side of the test                        |
|  [06]   | Match arm deleted beside a `_` arm          | Row routed into each arm                             |
|  [07]   | Match guard replaced with `true` or `false` | Row the guard accepts beside a row it refuses        |
|  [08]   | Field deleted from a literal with `..base`  | Assertion on the whole record                        |

## [03]-[OUTCOMES]

`<output>/mutants.out/` holds `caught.txt`, `missed.txt`, `timeout.txt`, `unviable.txt`, `outcomes.json`, a diff per mutant, and a nextest log per mutant under `log/`:
- Exit status 4 means a failing baseline, 3 a timeout, 2 a missed mutant, 1 a usage error, and 0 none, read in that order of precedence
- Timeouts mark a mutant hanging a test (a loop bound flipped), and a test's own deadline turns it into a catch
- Unviable mutants fail to build and test nothing

Each test's caught mutants come from the logs of one whole-suite run with `-- --no-fail-fast`, where nextest prints a failing test twice, once as it fails and once in its summary. Counting each test once per log gives each test's caught count, a log of a mutant in `timeout.txt` naming tests still running at the kill:

```bash
rg -o -H '(?:FAIL|TIMEOUT) +\[.*\) \S+ (\S+)$' -r '$1' <output>/mutants.out/log/*.log | sort -u | cut -d: -f2- | sort | uniq -c | sort -n
```

Logs naming one test alone give the mutants no other test catches, counted per test:

```bash
rg -o -H '(?:FAIL|TIMEOUT) +\[.*\) \S+ (\S+)$' -r '$1' <output>/mutants.out/log/*.log | jq -Rrn '
    [inputs | capture("^(?<log>[^:]+):(?<test>.+)$")] | group_by(.log) | map(map(.test) | unique | select(length == 1)[0])
    | group_by(.)[] | "\(length)\t\(.[0])"'
```

- Tests absent from the first count catch nothing, and a test in the second holds a catch no other test makes
- Missed mutants take one verdict each: a case red against it, deletion of code with no effect, or a rebuild of a form both versions compute alike
- Mutants over code with cost or log events as its contract (a capacity hint, a cache, an audit line) take a benchmark or a `tracing-test` case

Whole-suite runs over `line`, a reader of one line under a deadline and a byte limit, miss one mutant there:

```text
MISSED   <source>:<line>:<column>: replace match guard count as u64 == limit with true in line
```

Its guard separates a line cut at its byte limit from a peer closing before its newline, and no row sent a short line then a close. Its next row writes that partition and sees it red under the mutant.

## [04]-[PROOF]

One test's caught mutants are those its filtered run fails on, every other test out:
- `(::|$)` in a filter over one function leaves out functions with a longer name, and `-- -E 'test(=<test>)'` filters a run to one row
- Suites catch the same set before and after a deletion when the deleted tests held nothing the rest miss
