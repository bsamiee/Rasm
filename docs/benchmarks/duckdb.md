# [DUCKDB_BENCHMARKS]

Benchmark guide for DuckDB SQL: when SQL earns a suite, the triggers that start one, the profile read in place of a suite, and the form a triggered suite takes. Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

## [01]-[VERDICT]

DuckDB SQL earns a suite only when code a case can import runs it, at a size where the engine's time outweighs the caller's I/O:
- Benchmarks of engine work the caller neither owns nor configures measure a DuckDB release, which DuckDB's own regression CI gates
- Agent scripts with a capped input, and CLI heredocs with placeholder values, hold no query text a case can load
- `tests/benchmarks/` gains no DuckDB case until a trigger in `[02]` fires

## [02]-[TRIGGERS]

Each trigger names its evidence and the suite it starts:
- `libs/` or `products/` code imports a DuckDB client -> host-language suite, one case per query
- `@rasm/database` gains a DuckDB dialect -> engine row beside `sqlite` and `pglite` in `libraries/data/database.bench.ts`
- Rasm code sets `memory_limit`, `threads`, or `temp_directory`, or reads Parquet over `httpfs` -> spill, thread, and cache-state cases of `[04]`
- Agent scripts holding DuckDB SQL move into a library or product, or their input cap rises -> cases over its queries
- Warm-cache script runs spend more time in DuckDB than in its network or file I/O -> same cases
- Heredoc SQL moves into a script or `.sql` file a caller loads -> cases over that file's queries

CLI rc files (threads, extension loads, secrets) set start cost for every heredoc call, which the machine configuration measures with `hyperfine`, never a suite.

## [03]-[DIAGNOSIS]

Diagnosis before a trigger fires reads one profile per query and fixes the query in its caller. Python profiles in process without printing a plan to the terminal:

```python
connection.execute("SET enable_profiling = 'no_output'")
connection.execute("SET tracked_metrics = ['query.*', 'system.*']")
connection.execute(query).fetchall()
profile = connection.get_profiling_information(format="json")
```

CLI runs read no `~/.duckdbrc` through `-init /dev/null` and keep plain output through `-no-agent`:

```bash
duckdb -no-agent -init /dev/null <db> <<'SQL'
SET threads = 1;
EXPLAIN (ANALYZE, FORMAT json) <query>;
SQL
```

Profile facts:
- `enable_profiling` takes `json`, `query_tree`, `query_tree_optimizer`, or `no_output`, and `profiling_coverage` takes `SELECT` or `ALL`
- `enable_profiling()` of the Python connection selects `query_tree` and prints every plan to the terminal
- `tracked_metrics` globs select metric groups, and `profiling_output` writes the profile to a file
- JSON groups metrics under `query`, `system`, `io`, `storage`, `planner`, `physical_planner`, and `optimizer`, with the plan under `operator`
- Each operator holds `name`, `timing`, `intermediate_rows`, `intermediate_size_bytes`, and `extra_info` with its join condition
- `BLOCKWISE_NL_JOIN` or `NESTED_LOOP_JOIN` on a join the caller intends as a lookup marks a non-equi condition to rewrite
- `regexp_full_match` with a column pattern joins blockwise and compiles its pattern per row pair

## [04]-[SUITE_FORM]

Form of a suite once a trigger fires, in the caller's language and its `tests/benchmarks/<language>/` project:
- Harness: the language's own (`pytest-benchmark` through `rasm.testing.bench` for Python), never DuckDB's `benchmark_runner`
- Files: SQL stays with its caller, cases go in `tests/benchmarks/<language>/<project>/<domain>/` named for the subject (`bench_run_history.py`)
- Query text: cases import it from the caller's module, never a copy
- Fixtures: table macros in `tests/support/<language>/` build rows in DuckDB over real distributions (jobs per run, failure share)
- Determinism: generators derive values from `hash(i, seed, '<column>')`, as `random()` after `setseed` differs per thread
- Sizes: one case per decade up to the caller's ceiling, named `runs=<n>`
- Results: timed work fetches every column as the caller does, and an `extra_info` digest of the rows guards the answer
- Threads: cases set `threads` to 1 and to the performance-core count, never DuckDB's detected default
- Cache states: `warm` (same connection), `instance` (new database, OS cache warm), and `os` (after `sudo purge` or `drop_caches`), one case each
- Spill: cases set `memory_limit` below the working set and a per-case `temp_directory`
- Profiling: timed rounds run with profiling off, and one extra `no_output` run records metrics

Metrics of the profiled run reach the `Suite` as finite `extra_info` values, each a row the gate's metric table gains before the first baseline:

| [INDEX] | [PROFILE_METRIC]                | [EXTRA_INFO]                   | [CLASS] |
| :-----: | :------------------------------ | :----------------------------- | :------ |
|  [01]   | `query.total_intermediate_rows` | `intermediate_rows`            | Exact   |
|  [02]   | `query.total_rows_scanned`      | `rows_scanned`                 | Exact   |
|  [03]   | `system.peak_buffer_memory`     | `buffer_peak_bytes`            | Sampled |
|  [04]   | `system.total_bytes_spilled`    | `spilled_bytes`                | Sampled |
|  [05]   | `system.peak_temp_dir_size`     | `temp_peak_bytes`              | Sampled |
|  [06]   | `io.total_bytes_read`           | `read_bytes`, `os` cache state | Sampled |
|  [07]   | Host footprint                  | `footprint_bytes`              | Sampled |

`Pytest.decode` maps `stats.data` to `wall_ns`, which gates under `paired` alone. `system.peak_buffer_memory` counts buffer manager allocations alone, so result materialization needs the host footprint.

Case over a caller's query, timed with profiling off and profiled once:

```python
@pytest.fixture(scope="module", params=(100, 1_000), ids=lambda n: f"runs={n}")
def database(request: pytest.FixtureRequest) -> Iterator[duckdb.DuckDBPyConnection]:
    with duckdb.connect(config={"threads": 1, "TimeZone": "UTC"}) as connection:
        connection.execute(FIXTURE)
        connection.execute("CREATE TABLE records AS FROM records_fixture($n, $seed)", {"n": request.param, "seed": 0x5EED})
        yield connection


@pytest.mark.parametrize("name", tuple(QUERIES))
def test_query(benchmark: BenchmarkFixture, database: duckdb.DuckDBPyConnection, name: str) -> None:
    rows = benchmark.pedantic(lambda: database.execute(QUERIES[name]).fetchall(), rounds=10, warmup_rounds=1)
    database.execute("SET enable_profiling = 'no_output'")
    database.execute("SET tracked_metrics = ['query.*', 'system.*']")
    database.execute(QUERIES[name]).fetchall()
    profile = msgspec.json.decode(database.get_profiling_information(format="json"), type=Profile)
    database.execute("RESET enable_profiling")
    benchmark.extra_info |= {
        "intermediate_rows": profile.query.total_intermediate_rows,
        "buffer_peak_bytes": profile.system.peak_buffer_memory,
        "spilled_bytes": profile.system.total_bytes_spilled,
        "digest": digest_bytes(repr(rows).encode()),
    }
```

`FIXTURE` holds the table macro, `QUERIES` maps each query name to its text in the caller's module, and `Profile` is a frozen `msgspec.Struct` over the `query` and `system` groups.

Anti-patterns beside the fix:

| [INDEX] | [ANTI_PATTERN]                                 | [FIX]                                               |
| :-----: | :--------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Benchmark of a client call or engine feature   | No benchmark until a trigger fires                  |
|  [02]   | Suite to find a slow query                     | One profile in `[03]`, fix in the caller            |
|  [03]   | One row count                                  | Decades up to the caller's ceiling                  |
|  [04]   | `SELECT count(*) FROM (<query>)` as timed work | Caller's own fetch of every column                  |
|  [05]   | Literal inputs in query text                   | `$name` parameters or fixture columns               |
|  [06]   | `enable_profiling()` during timed rounds       | One extra `no_output` run                           |
|  [07]   | Default `threads`                              | Explicit 1 and performance-core count               |
|  [08]   | Cold and warm rounds in one series             | Separate cache-state cases                          |
|  [09]   | CLI process per sample                         | In-process client, new instance per `instance` case |
|  [10]   | TPC-H or ClickBench timings gating Rasm code   | Rasm's own queries over fixtures of their schema    |
