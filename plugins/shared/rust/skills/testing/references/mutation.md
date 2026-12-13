# [MUTATION]

`cargo mutants` builds and tests each mutant in a copy of the workspace, where a failing test run catches the mutant and a passing run misses it.

## [01]-[RUNS]

`.cargo/mutants.toml` holds choices every run shares:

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

Suites testing `<crate>` are packages with a test target that depend on it:

```bash
cargo metadata --format-version 1 --no-deps | jq -r --arg crate '<crate>' '.packages[] | select(any(.targets[]; .kind == ["test"]) and any(.dependencies[]; .name == $crate)) | .name'
```

- Libraries under `[lib] test = false` hold no tests, so a run without `--test-package` reads every mutant of `<crate>` as missed
- `--test-package` names packages tested for the baseline and every mutant, in place of the mutated package's own tests
- Command-line flags replace config scalars and `test_package`, and list keys (`exclude_globs`, `additional_cargo_args`) append
- `gitignore = true` keeps git-ignored trees out of each copy, which with the key unset takes every build and cache folder but a root `target`
- `exclude_globs` keeps `[lib]` and `[[bin]]` targets of test packages out of runs mutating more than `<crate>`, as every such target takes mutants
- `build.warnings='allow'` keeps `warn`-level lints from failing mutant builds under `build.warnings = "deny"`
- Lints at `deny` or `forbid`, rustc's deny-by-default lints included, mark a mutant they reject unviable
- `cap_lints = true` puts `--cap-lints=warn` in `CARGO_ENCODED_RUSTFLAGS`, replacing `build.rustflags`, so `warn`-level workspaces leave it unset
- `--no-tests=warn` makes a mutant whose filtered run selects no test read as missed, where nextest's exit status 4 otherwise counts it as caught
- Profile `mutants` ends each mutant's run at its first failing test, which decides the mutant

Scope flags select what a run mutates:

| [INDEX] | [SCOPE]              | [FORM]                                                                |
| :-----: | :------------------- | :-------------------------------------------------------------------- |
|  [01]   | Files                | `--file <glob>`, `--exclude <glob>`, merged with config               |
|  [02]   | Changed lines        | `--in-diff <diff>`                                                    |
|  [03]   | Mutant names         | `--re <regex>`, `--exclude-re <regex>` over names `--list` prints     |
|  [04]   | Packages mutated     | `-p <package>`, `--workspace`                                         |
|  [05]   | Parallel builds      | `-j <jobs>`, each job a copy of the tree                              |
|  [06]   | Machines             | `--shard <k>/<n>`, `<k>` counting from 0 below `<n>`                  |
|  [07]   | Last run's survivors | `--iterate`, skipping mutants an earlier run caught or found unviable |

- Mutant names read `<source>:<line>:<column>: <change> in <function>`, so an edit above a mutant renames it for `--re` and `--iterate` alike
- `--re` reads a regex, so a mutant name passes with each metacharacter (`+`, `*`, `|`, `(`) escaped, as an unescaped one matches other mutants
- `-E` before `--` is `--exclude-re` and drops mutants, and `-E` after `--` is nextest's filterset selecting the tests each mutant runs
- `cargo mutants --list` with a run's flags prints the set it tests, and `--list --json` adds each mutant's genre, function, and span
- Struct field deletions join every run of their file whatever `--re` and `--exclude-re` state
- Targets of kinds other than library and binary (tests, benches, examples, build scripts) take no mutants
- Items under `#[cfg(test)]` or an attribute whose path ends in `test`, `unsafe fn`, and empty bodies take no mutants
- Associated functions named `new` and arguments of `with_capacity` calls take no mutants, while a free function named `new` takes them
- `--in-diff` exits 5 for a diff the tree no longer matches and 6 for an unreadable diff file
- `--in-diff` reads `b/` prefixes or none, so its diff comes from `git diff --default-prefix`, as `diff.mnemonicPrefix` paths match no mutant
- `--in-diff` exits 0 with nothing tested for text that is no diff or a diff touching no mutant (a diff of tests alone)

## [02]-[OPERATORS]

Each genre of mutant names the case that catches it:

| [INDEX] | [MUTANT]                                                                         | [CAUGHT_BY]                                          |
| :-----: | :------------------------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Body replaced by stock values of its return type (`()`, `0`, `1`, `true`, empty) | Output no stock value equals, a `()` body's effect   |
|  [02]   | Body replaced by `Err(<expr>)`, `<expr>` an `error_values` entry                 | Row asserting a success path's `Ok` value            |
|  [03]   | Ordering comparison swapped, `<` to `<=` and `>` to `>=` included                | Rows below, at, and one past the limit               |
|  [04]   | `&&` to `\|\|`, `\|\|` to `&&`                                                   | One row per sub-condition deciding the outcome       |
|  [05]   | Arithmetic, bit, or shift operator swapped, compound forms included              | Hand-worked values the swapped operators disagree on |
|  [06]   | `==` and `!=` swapped, `!` or unary `-` deleted                                  | Rows on each side of the test, a nonzero under `-`   |
|  [07]   | Unguarded match arm deleted beside a `_` arm                                     | Row routed into each arm                             |
|  [08]   | Match guard replaced with `true` or `false`                                      | Row the guard accepts beside a row it refuses        |
|  [09]   | Field deleted from a literal with `..base`                                       | Assertion on the whole record                        |

## [03]-[OUTCOMES]

`<output>/mutants.out/` holds `caught.txt`, `missed.txt`, `timeout.txt`, `unviable.txt`, `outcomes.json`, a diff per mutant, and a nextest log per mutant under `log/`:
- Exit status 4 means a failing baseline, 3 a timeout, 2 a missed mutant, 1 a usage error, and 0 none, read in that order of precedence
- Timeouts mark a mutant hanging a test (a loop bound flipped), and a test's own `slow-timeout` deadline turns it into a catch
- Unviable mutants fail to build and take no case

Logs of one whole-suite run with `-- --no-fail-fast` give each test's caught count, then per test the count of mutants no other test catches:

```bash
LINE='(?:FAIL(?: \+ LEAK)?|TIMEOUT|ABORT(?: SIG \d+)?|SIG(?!TERM|KILL)[A-Z]+) +\[.*\) \S+ (\S+)$'
rg -P -o -H "$LINE" -r '$1' <output>/mutants.out/log/*.log | sort -u | cut -d: -f2- | sort | uniq -c | sort -n
rg -P -o -H "$LINE" -r '$1' <output>/mutants.out/log/*.log | jq -Rrn '
    [inputs | capture("^(?<log>[^:]+):(?<test>.+)$")] | group_by(.log) | map(map(.test) | unique | select(length == 1)[0])
    | group_by(.)[] | "\(length)\t\(.[0])"'
```

- `LINE` matches every failing nextest status (a failure, a leak, its own timeout, a crash signal) except a timeout kill's `SIGTERM` and `SIGKILL`
- Nextest prints a failing test as it fails and again in its summary, so both commands count a test once per log
- Tests absent from the first count catch nothing, and a test in the second holds a catch no other test makes
- Missed mutants take one verdict each: a case red against it, deletion of code with no effect, or a rebuild of a form both versions compute alike
- Mutants over code with cost or log events as its contract (a capacity hint, a cache, an audit line) take a benchmark or a `tracing-test` case
