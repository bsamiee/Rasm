# [DUCKDB]

Set-based DuckDB SQL: relations as values, structs and unions as records and sums, lambdas and macros as functions, and variables as inputs.

## [01]-[SHAPES]

Columns hold typed values decoded once at the read, structs are products, a `UNION` type closes a sum, and a declaration exists only to name a type or a relation other statements reuse:
- `read_json($src, columns = {...})` and `read_csv($src, columns = {...})` fix each type at the boundary, and later stages never cast a string
- `CREATE TYPE kind AS ENUM (FROM t SELECT DISTINCT kind ORDER BY ALL)` derives a closed set from data, and `'<v>'::kind` raises on an unknown value
- `SELECT o FROM orders o` yields each row as one struct, `to_json(o)` renders it, and `s.*` expands a struct back into columns
- `{sku: x, qty: n}` builds a record, `struct_update`, `struct_insert`, and `struct_concat` derive one, and `remap_struct` maps it onto a target type
- `* EXCLUDE (a)`, `* REPLACE (expr AS a)`, `* RENAME (a AS b)`, and `* LIKE '<pattern>'` reshape a row without restating its columns
- `unnest(xs, recursive := true)` flattens nested lists and structs, and `max_depth := 2` stops one level down
- Union member reads (`d.ship.days`) yield `NULL` under other tags and fail at bind when misspelled, while `union_tag(d) = '<typo>'` matches nothing
- `VARIANT` holds schema-less values shredded into columns, `v.a.b[1]` reads a path, and `variant_type` and `variant_keys` read shape
- `json_transform(j, json_structure(<sample>))` decodes JSON text into a type derived from a sample
- Keywords used as struct keys or aliases (`when`, `days`) take double quotes or the `name: expr` prefix form, as the parser reads them as keywords
- Validation unions one problem query per rule by name and raises one record holding every problem through `error`

```sql
WITH problems AS (
    FROM orders SELECT rule: 'nonempty', id WHERE len(lines) = 0
    UNION ALL BY NAME
    FROM orders, unnest(lines) AS l(line) SELECT rule: 'positive', id, sku: line.sku WHERE line.qty <= 0
)
FROM problems SELECT if(count() = 0, 0, error(to_json({kind: 'invalid', problems: list(problems)})));
```

## [02]-[FUNCTIONS]

Macros expand at their call site and bind there, lambdas pass behavior into list functions, and table macros return relations:

| [INDEX] | [FORM]                               | [MEANING]                                                                              |
| :-----: | :----------------------------------- | :------------------------------------------------------------------------------------- |
|  [01]   | `CREATE MACRO f(x) AS <expr>`        | Scalar macro, an aggregate in its body making it an aggregate                          |
|  [02]   | `CREATE MACRO f(t) AS TABLE <query>` | Table macro called in `FROM`, `query_table(t)` reading a table name or a list of names |
|  [03]   | `f(x, y := NULL)`                    | Default bound at `CREATE`, `coalesce(y, getvariable('y'))` reading a variable per call |
|  [04]   | `f (a) AS ..., (a, b) AS ...`        | Overloads by arity and parameter type in one statement, table bodies in parentheses    |
|  [05]   | `lambda x, i: <expr>`                | Element and optional 1-based index, the index always last                              |
|  [06]   | `xs.list_filter(...).list_sum()`     | Dot chaining passing the left value as first argument                                  |
|  [07]   | `PREPARE q AS ... $name`             | Named parameter, `EXECUTE q` filling it from its session variable at each run          |

```sql
CREATE MACRO total(lines) AS list_sum([l.qty * l.price FOR l IN lines IF l.qty > 0]);
CREATE MACRO tally
    (t, key) AS TABLE (FROM query_table(t) SELECT COLUMNS([key]), n: count() GROUP BY ALL),
    (t) AS TABLE (FROM query_table(t) SELECT n: count());
```

Signature rules:
- Macro calls pass named arguments with `:=`, as `=` compares and passes a boolean positionally
- `CREATE MACRO lib.f(x)` stores a macro in attached database `lib`, called by the same path, and `CREATE TEMP MACRO` ends with its connection
- Table macro bodies bind at `CREATE`, and a file name reaches a call only as a parameter (`read_pipe(src := '/dev/stdin')`)
- `COLUMNS([key])` selects a column by exact name from a parameter, and `COLUMNS(key)` reads a string as a regular expression
- Lambdas hold scalar expressions without subqueries, and names resolve to inner lambda, outer lambda, column, then macro parameter
- `[f(x) FOR x, i IN xs IF p(x, i)]` maps and filters in one pass, and `list_reduce(xs, lambda a, x: ..., init)` folds

## [03]-[BRANCHING]

Each decision takes the narrowest form that decides it:

| [INDEX] | [DECIDES]    | [FORM]                                                                                          |
| :-----: | :----------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | Key to value | `MAP {'a': 1}[k]`, `SWITCH(k, MAP {...}, <default>)`, a join to a `VALUES` table                |
|  [02]   | First rule   | `arg_min(r.plan, r.rank)` over rule rows joined on their predicates                             |
|  [03]   | Union member | `coalesce(f(d.pickup), g(d.ship))`, each member `NULL` under other tags                         |
|  [04]   | Condition    | `if(c, a, b)`, `CASE WHEN` arms in priority order, `CASE x WHEN` per value                      |
|  [05]   | Membership   | `x IN (...)`, `list_contains`, `list_has_any`, `EXISTS (FROM ...)`, `SEMI JOIN`, `ANTI JOIN`    |
|  [06]   | Aggregate    | `count() FILTER (c)`, `quantile_cont(x, [0.5, 0.9]) FILTER (c)` per variant in one scan         |
|  [07]   | Null         | `coalesce`, `IS DISTINCT FROM`, `nullif`, `IGNORE NULLS` in window functions                    |
|  [08]   | Columns      | `WHERE COLUMNS(*) IS NOT NULL` joining with `AND`, `greatest(UNPACK(COLUMNS(*) = v))` with `OR` |

```sql
CREATE TABLE rules AS FROM (VALUES
    (1, ['linux'], ['ci'], 'full'),
    (2, ['darwin', 'windows'], NULL, 'native'),
    (3, NULL, NULL, 'skip')
) r(rank, os, host, plan);
FROM ctx JOIN rules r ON coalesce(list_contains(r.os, ctx.os), true) AND coalesce(list_contains(r.host, ctx.host), true)
SELECT ctx.*, plan: arg_min(r.plan, r.rank) GROUP BY ALL;
```

Branch rules:
- Rule rows rank priority, a `NULL` list matches any value, and a last row with every list `NULL` makes the decision total
- `CASE` takes the first true arm and yields `NULL` without `ELSE`, and `CASE`, `if`, and `coalesce` evaluate an arm only for rows reaching it
- `NULL` in `=` or `IN` yields `NULL` and `WHERE` drops the row, while `IS [NOT] DISTINCT FROM` compares `NULL` as a value
- `NOT IN (subquery)` yields no row once the subquery holds a `NULL`, and `ANTI JOIN` or `NOT EXISTS` states absence
- Comparing an `ENUM` or a union tag with a misspelled literal matches nothing, and `'<v>'::kind` raises at the literal
- `~` matches a regular expression anywhere in a string, and `regexp_full_match` requires the whole string
- Integer `//` and `%` by zero raise, `TRY(a // b)` yields `NULL`, and `/` by zero yields `inf`

## [04]-[ITERATION]

Relations iterate: a join nests, an aggregate folds, a window scans, `unnest` unfolds, and a recursive CTE iterates to a fixpoint:

| [INDEX] | [SHAPE]  | [FORM]                                                                                                        |
| :-----: | :------- | :------------------------------------------------------------------------------------------------------------ |
|  [01]   | Fold     | `list(x ORDER BY t)`, `string_agg(x, ',' ORDER BY t)`, `histogram(x)`, `arg_max(x, y)`, `list_reduce`         |
|  [02]   | Scan     | `sum(x) OVER w`, `lag(x, 1, d IGNORE NULLS)`, `fill(x)`, `ROWS`, `RANGE`, `GROUPS` frames with `EXCLUDE`      |
|  [03]   | Unfold   | `unnest(xs)`, `range(n)`, `generate_series(a, b, step)`, `string_split(s, sep)`, `unnest(xs) WITH ORDINALITY` |
|  [04]   | Top      | `QUALIFY row_number() OVER (PARTITION BY k ORDER BY t DESC) = 1`, `arg_max(x, y, n)`, `max(x, n)`             |
|  [05]   | Zip      | `list_zip(a, b)`, `POSITIONAL JOIN`, `list_select(xs, idx)`, `list_where(xs, mask)`                           |
|  [06]   | Group    | `GROUP BY ALL`, `GROUP BY unnest(tags)`, `GROUP BY ROLLUP (a, b)` with `grouping()`, `PIVOT`, `UNPIVOT`       |
|  [07]   | Match    | `ASOF JOIN` on nearest preceding key, `NEAREST k BY SIMILARITY <expr>`, `LATERAL` per-row subquery            |
|  [08]   | Fixpoint | `WITH RECURSIVE r USING KEY (k, min(v))` with `UNION`, `recurring.r` reading accumulated rows                 |

```sql
WITH RECURSIVE reach(node, dist) USING KEY (node, min(dist)) AS (
    SELECT $origin, 0
        UNION
    SELECT e.dst, r.dist + e.weight FROM reach r JOIN edges e ON e.src = r.node
)
FROM reach ORDER BY ALL;
FROM jobs SELECT name, p90: quantile_cont(seconds, 0.9), slowest: arg_max(id, seconds, $top) GROUP BY ALL ORDER BY p90 DESC;
```

Iteration rules:
- `GROUP BY ALL` groups by every select item without an aggregate, and `ORDER BY ALL` sorts by every column left to right
- Select items read earlier aliases (`SELECT a: x + 1, b: a * 2`), and `WHERE`, `GROUP BY`, and `HAVING` read select aliases
- `USING KEY` keeps one row per key, `UNION` forwards new or changed keys and stops at a fixpoint, and `UNION ALL` loops on a cycle
- Recursive CTEs without `USING KEY` append every iteration's rows, and a walk carrying a visited list grows per path
- `list(x)` keeps `NULL` elements while other aggregates skip them, and `list(x) FILTER (x IS NOT NULL)` drops them
- `arg_max(x, y)` skips rows where `x` or `y` is `NULL`, and `arg_max_nulls_last` keeps `NULL` values of `x`
- `fill(x) OVER (PARTITION BY k ORDER BY t)` interpolates `NULL` values linearly from one numeric or temporal sort key
- CTEs referenced once inline, and `AS MATERIALIZED` evaluates a CTE once for every reference, data-modifying CTEs included

## [05]-[FAILURE]

Absence is `NULL` or zero rows, an expected failure is a reject row or a problem row, a defect raises, and the CLI turns a raise into an exit status:
- `TRY(expr)`, `try_cast(x AS T)`, and `try_strptime(s, [<fmt>, <fmt>])` yield `NULL` in place of raising
- `x IS NOT NULL AND try_cast(x AS T) IS NULL` lists values a decode refuses, as `NULL` marks both absence and refusal
- `read_csv(..., store_rejects = true)` loads valid rows and records each refused row in `reject_errors`, with `reject_scans` naming its file
- `error(msg)` raises at the row reaching it, and `error(to_json(<record>))` carries structured problems
- `$name` raises on an unset variable, and optional inputs read `coalesce(getvariable('name'), <default>)` as `getvariable` yields `NULL`
- Explicit transactions abort on any error, binder errors included, and accept nothing until `ROLLBACK`
- `SELECT NULL AS x` makes a column of type `NULL` that refuses later values, and `NULL::VARCHAR AS x` types it
- `count()` yields 0 on no rows while `sum` and `max` yield `NULL`, and `coalesce(sum(x), 0)` keeps a sum numeric
- Scripts run every statement after a failure and exit 1, `-bail` stops at the failure, and `max_execution_time` bounds a query
- Agent mode writes each error to stderr as one JSON object holding `exception_type`, `exception_message`, and `position`
- `DESCRIBE <query>` binds without scanning, checking names and types before a slow read

```sql
CREATE TABLE rows AS FROM read_csv($src, header = true, columns = {id: 'BIGINT', qty: 'INTEGER', day: 'DATE'}, store_rejects = true);
FROM reject_errors SELECT error_type, column_name, n: count(), sample: arg_min(csv_line, line) GROUP BY ALL ORDER BY n DESC;
```

## [06]-[EFFECTS]

DuckDB has no effect system: one script reads files, attachments, environment, and time once at its top, and every later statement reads tables:

| [INDEX] | [EFFECT]  | [FORM]                                                                                                               |
| :-----: | :-------- | :------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Files     | `read_csv`, `read_json`, `read_parquet`, `read_text`, `read_blob` over a glob or a list, `filename = true`           |
|  [02]   | Schemas   | `union_by_name = true` merging keys across rows and files, `hive_partitioning = true` decoding `k=v` folders         |
|  [03]   | Pipes     | `read_json('/dev/stdin', format = 'newline_delimited')`, `COPY (<query>) TO '/dev/stdout' (FORMAT json)`             |
|  [04]   | Databases | `ATTACH getenv('<NAME>') AS a (READ_ONLY)` over SQLite, DuckDB, or a `postgres:` path, each extension loading itself |
|  [05]   | Values    | `getenv('<NAME>')`, `SET VARIABLE v = (<subquery>)`, `glob('<pattern>')`, `now()`, `current_setting('<name>')`       |
|  [06]   | Output    | `-json` array, `-jsonlines` rows, `-csv`, or agent mode Markdown with typed headers, a row footer, and truncation    |
|  [07]   | Writes    | `COPY ... TO '<dir>' (FORMAT parquet, PARTITION_BY (k), PARTITION_PATH <expr>, ORDER_BY (t))`, `RETURN_STATS`        |

```bash
SRC=<dir> duckdb -jsonlines <<'SQL'
SET VARIABLE files = (FROM glob(getenv('SRC') || '/*.ndjson') SELECT list(file));
SET VARIABLE since = now() - INTERVAL 7 DAY;
FROM read_json($files, format = 'newline_delimited', union_by_name = true, filename = true)
SELECT filename, kind, n: count(), p95: quantile_cont(rtt_ms, 0.95) WHERE ts::TIMESTAMPTZ >= $since GROUP BY ALL ORDER BY ALL;
SQL
```

Effect rules:
- Quoted heredocs pass SQL untouched on stdin, and values enter through `getenv` from a prefix assignment in place of spliced text
- `-c` inside double quotes needs `\$` before each variable, and a heredoc or `-f <file>` keeps `$name` literal
- Table function arguments and `LIMIT` take constants, variables, and `getenv`, so `read_csv($files)` and `LIMIT $top` read one input each
- Readers infer types from a leading sample of rows, and `columns = {...}` fixes them and skips inference
- `read_json_objects` yields one `JSON` value per document, and `->>` and `json_extract` read paths when shapes vary per row
- `ATTACH` takes any non-`NULL` expression as its path and reads the type from a file header or a `sqlite:` or `postgres:` prefix
- `READ_ONLY` attaches never write the file, and a second database reads as `a.<table>` beside local tables
- Sources read by more than one statement go into one table through `CREATE TABLE AS`, as each `read_*` call parses its files again
- Agent mode starts when an agent variable is set and stdout is no terminal, and `-json`, `-csv`, or `-no-agent` turn it off
- Agent output past its row and byte limits keeps first and last rows, and `.maxrows -1` renders every row
- `WITH moved AS MATERIALIZED (DELETE FROM t WHERE <c> RETURNING *) INSERT INTO archive FROM moved` moves rows in one statement

## [07]-[DENSITY]

DuckDB derives column lists, pivots, and repeated expressions from the schema, and one expression replaces a hand-written line per column:
- `COLUMNS(*)`, `COLUMNS('<regex>')`, `COLUMNS(lambda c, i: ...)`, and `COLUMNS($names)` apply one expression to each matched column
- `min(COLUMNS(*)) AS "min_\0"` names each result from its column, and `COLUMNS('(.+)_ms$') / 1000 AS '\1_s'` renames by capture group
- `UNPACK(COLUMNS(...))` spreads columns into a variadic call (`coalesce`, `greatest`, `concat_ws`), and `*COLUMNS(*)` spells it directly
- `UNPIVOT t ON COLUMNS(* EXCLUDE (id)) INTO NAME k VALUE v` turns columns into rows, and `PIVOT t ON k USING sum(v)` derives columns from values
- `query_table(['a', 'b'], true)` unions tables by name, and `query_table($tables)` reads a list a catalog query built
- `duckdb_tables()`, `duckdb_columns()`, `DESCRIBE`, and `SUMMARIZE` read schema and statistics as rows other queries consume
- `UNION ALL BY NAME` and `INSERT INTO t BY NAME` match columns by name, and `INSERT OR REPLACE` and `MERGE INTO` upsert
- `regexp_extract(s, '<pattern>', ['a', 'b'])` returns a struct of named groups, and `parse_path`, `parse_filename`, and `string_split` read paths
- `.manual <function>` and `duckdb_functions()` print signatures and examples from the running build

```sql
CREATE MACRO null_share(t) AS TABLE
    UNPIVOT (FROM query_table(t) SELECT 1 - count(COLUMNS(*)) / count()) ON COLUMNS(*) INTO NAME col VALUE share;
SET VARIABLE tables = (FROM duckdb_tables() SELECT list(table_name) WHERE schema_name = current_schema());
FROM query_table($tables, true) SELECT COLUMNS(lambda c: ends_with(c, '_ms')) / 1000;
```

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                        |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | Shell value spliced into SQL (`'$dir/*.json'`, `'%<word>%'`)    | `getenv` in a quoted heredoc, `SET VARIABLE`, and `$name`        |
|  [02]   | Literal repeated across statements (path, threshold, name)      | One `SET VARIABLE` read as `$name` or a prepared parameter       |
|  [03]   | `GROUP BY` or `ORDER BY` restating select items                 | `GROUP BY ALL`, `ORDER BY ALL`                                   |
|  [04]   | Column list copied to drop, rename, or change one column        | `* EXCLUDE`, `* RENAME`, `* REPLACE`                             |
|  [05]   | Same expression written per column                              | `COLUMNS(...)` with `\0` or capture-group aliases                |
|  [06]   | One query or subquery per condition, joined afterward           | `FILTER (c)` per aggregate in one scan                           |
|  [07]   | Self-join for previous, next, or latest row                     | `lag`, `lead`, `arg_max`, `QUALIFY row_number() ... = 1`         |
|  [08]   | `CASE` chain mapping one value to another                       | `MAP {...}[k]`, `SWITCH`, or a join to a `VALUES` table          |
|  [09]   | `CASE` chain of rule predicates over shared columns             | Rule rows with a rank, `arg_min(plan, rank)`                     |
|  [10]   | Tag string switching a computation (`kind = 'ship'`)            | `UNION` type member reads, `ENUM` casts at the boundary          |
|  [11]   | `split_part` chains and `substr` offsets parsing one string     | `regexp_extract(s, p, [names])`, `parse_path`, `->>` paths       |
|  [12]   | `x -> x + 1`, `list_transform(list_filter(...))` nesting        | `lambda x: x + 1`, `[f(x) FOR x IN xs IF p(x)]`                  |
|  [13]   | Near-identical selects unioned per table or per column          | `query_table(list, true)`, `UNPIVOT ... ON COLUMNS(*)`           |
|  [14]   | `ignore_errors = true`, `CAST` repeated at each use of a column | `store_rejects`, one typed `columns =` decode                    |
|  [15]   | Recursive CTE carrying visited lists or rereading every row     | `USING KEY` with an aggregate payload and `UNION`                |
|  [16]   | Shell loop starting DuckDB per file, `2>/dev/null` around it    | One `read_*` over a glob or list with `filename = true`, `-bail` |
