# [JQ]

Expression-oriented jq: generators as the list monad, path expressions as optics, closures as parameters, and modules as namespaces.

## [01]-[SHAPES]

Objects are products, a `kind` tag closes a sum, and a def exists only to refine a shape, eliminate a sum, or name a path other code reuses:
- `{$sku, $qty, $price}` builds a record from bound names and `$defaults * .` fills defaults deeply, so constructor defs and field lists go
- One generic def over a problem generator, a path table, or a keyed object replaces a def per shape, as `valid(problems)` refines every shape
- Object construction emits one object per generator output and none on `empty`, so `{rule: "positive", path: path(p)}` reports each failing path
- `valid(problems)` is identity on a conforming value, else one `error` record holding every problem
- `delivery(pickup; ship)` eliminates through disjoint `select` arms, so a new case changes its arity and stale callers fail compilation
- Rule `tag` runs `delivery(.; .)`, so eliminator arms state the tag set once and every later elimination stays total
- `.[]`, `..`, `select`, `//`, `first`, `limit`, `getpath`, and slices keep path tracking, and `reduce`, `foreach` state, and `last(f)` drop it
- One path expression serves reads, `path`, `|=`, `del`, and `pick` (`null` filling skipped slots), so getter and setter defs go
- `p = v` and `p += v` evaluate `v` once at `.` and yield one result per output, setting or combining every path of `p`
- `p |= f` runs `f` at each path value, keeps its first output, and deletes that path on `empty`
- `walk((arrays | unique), objects, (scalars | type))` derives a type from a sample, and `inside` tests one derived type against another
- `import "<m>" as m` qualifies defs as `m::f`, `include` splices them, and `modulemeta` lists their `defs`
- `import "<data>" as $d` binds `$d::d` to an array of the file's documents, so lookup tables stay JSON data
- With `have_decnum`, number literals keep full precision through `tostring`, `tojson`, and comparison until arithmetic converts them to doubles

```jq
def valid(problems): ([problems] | select(length > 0) | error({kind: "invalid", problems: .})) // .;
def delivery(pickup; ship): .delivery | (select(.kind == "pickup") | pickup), (select(.kind == "ship") | ship);
def order:
    valid(
        {rule: "nonempty", path: path(.lines | select(length == 0))},
        {rule: "positive", path: path(.lines[]? | select(.qty <= 0).qty)},
        {rule: "tag", path: path(select(isempty(delivery(.; .))).delivery.kind)}
    );
```

## [02]-[FUNCTIONS]

Defs are keyed by name and arity with `.` as implicit subject, so every def composes by `|` and its output count is part of its type:

| [INDEX] | [FORM]          | [MEANING]                                                                                     |
| :-----: | :-------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `def f(g)`      | Closure rerun at callee input per use, so `tally(.kind)` reads each element's own `.kind`     |
|  [02]   | `def f($x)`     | `def f(x): x as $x`, run once at caller input, body running per emitted value                 |
|  [03]   | `def f(xs)`     | Variadic: `[xs]` collects a stream argument, as `valid(<rule>, <rule>)`                       |
|  [04]   | `f/1` and `f/2` | Overload by arity: general def with defaulting overloads, as `tally`, `add`, `INDEX`          |
|  [05]   | `def f($opts)`  | `({size: 20} + $opts) as {$size, $from}` from a third orthogonal parameter on                 |
|  [06]   | Output count    | Total defs emit one value, partial defs emit `empty`, generators emit many, none emits `null` |

```jq
def tally(stream; key): reduce stream as $x ({}; .[$x | key | tostring] += 1);
def tally(key): tally(.[]; key);
```

Signature rules:
- Closures bind names in caller scope and run at callee input, so a callee hands a closure data through `.` alone, as `$x | key`
- `f("a", "b"; 1, 2)` over `def f($a; $b)` emits 4 results with the first argument varying slowest, so `$` parameters form products
- `map(f)` returns an array from either container, `map_values(f)` keeps keys, takes the first output, and drops a member on `empty`
- Self-calls run in constant stack when returning last with no closure over their own frame, so `def r: ., (f | r)` stays flat and `f($n - 1)` grows

## [03]-[BRANCHING]

Each decision takes the narrowest form that decides it:

| [INDEX] | [DECIDES]    | [FORM]                                                                                    |
| :-----: | :----------- | :---------------------------------------------------------------------------------------- |
|  [01]   | Key to value | `{left: ":-", right: "-:"}[$k] // error({kind: "unknown", $k})`, `getpath([$os, $cpu])`   |
|  [02]   | First rule   | `first(rules \| select(<match>)).then` over generator table, `[rules \| ...]` for all     |
|  [03]   | Type         | `(arrays \| f), (objects \| g), (scalars \| h)`, disjoint type filters emitting one arm   |
|  [04]   | Shape        | `. as [$k, $v] ?// {key: $k, value: $v} \| ...`                                           |
|  [05]   | Membership   | `IN("a", "b")`, `IN($ctx[.key]; .value[])`, `any(.tags[]; startswith("x"))`               |
|  [06]   | Conjunction  | `all(.qty > 0, .sku != null; .)` over predicate stream, `any(...; .)` as disjunction      |
|  [07]   | Update       | `select(c) \|= f` and `(select(c) \| .a) = v`, writing where `c` holds and passing `.` on |
|  [08]   | Emission     | `select(c) \| "", x` emitting both or none                                                |

```jq
def rules:
    {when: {os: ["linux"], host: ["ci"]}, then: "full"},
    {when: {os: ["darwin", "windows"]}, then: "native"},
    {when: {}, then: "skip"};
def decide($ctx): first(rules | select(all(.when | to_entries[]; IN($ctx[.key]; .value[])))).then;
```

Branch rules:
- Empty `when` sets hold vacuously, so a final catch-all row makes `decide` total
- `a // b` emits every truthy output of `a`, else `b`, and raises errors from `a`, so `false` counts as absent and a boolean table tests `has($k)`
- `?//` retries the next pattern on a destructuring or body error, binds unmatched variables to `null`, matches no literals, and raises the last error

## [04]-[ITERATION]

Pipes over generators form the list monad (`|` binds, `,` concatenates, `empty` is zero, `select` guards), and loops become consumers:

| [INDEX] | [SHAPE]   | [FORM]                                                                                                   |
| :-----: | :-------- | :------------------------------------------------------------------------------------------------------- |
|  [01]   | Fold      | `reduce .[] as {$sku, $qty} ({}; .[$sku] += $qty)`, patterns and `?//` in the binding                    |
|  [02]   | Scan      | `foreach g as $x (init; update; extract)`, `extract` emitting zero or more values per step               |
|  [03]   | Unfold    | `recurse(f; cond)`, `while(cond; f)`, `until(cond; f)`, `range($from; $upto; $by)`, `limit($n; g)`       |
|  [04]   | Stop      | `first`, `nth`, `limit`, `skip`, `isempty`, `any(g; p)`, `all(g; p)`, `label $out \| ... break $out`     |
|  [05]   | Zip       | `[$a, $b] \| transpose` padding with `null`, pairs as `[.[:-1], .[1:]] \| transpose`                     |
|  [06]   | Group     | `group_by(.a, .b)` sorting by key tuple, `bucket(key)` in first-seen order, `.[$k] //= $x` keeping first |
|  [07]   | Structure | `walk(f)` bottom-up, `(.. \| numbers) \|= f` at every match, `[tostream] - [$old \| tostream]` as diff   |

```jq
def fix(f): [., f] | until(.[0] == .[1]; .[1] | [., f]) | .[0];
def bucket(key): reduce .[] as $x ({}; ($x | key | tostring) as $k | .[$k][.[$k] | length] = $x);
def within($cap): [label $out | foreach .[] as $x (0; . + $x.qty; (select(. > $cap) | break $out), $x)];
```

Iteration rules:
- `reduce` and `foreach` keep the last output of an update as state and reset it to `null` on `empty`, and `foreach` extracts every output
- `reduce` owns its state, so `. + [$x]` and `=` through key and index paths (`.[$k][.[$k] | length] = $x`) write in place
- `|=` and `+=` through a nested path, `. as $s`, `[.[], $x]`, and a `foreach` extracting its state copy that state per step, so folds turn quadratic
- `fix` carries a `[current, next]` pair through `until`, so each step compares 2 states with no recursive def
- `{"true": [], "false": []} + bucket(p)` partitions in one pass with both keys present
- `break` out of `reduce` discards the accumulator, so `within` stops a `foreach` under `label` and keeps what it emitted
- `repeat(f)` reruns `f` on an unchanged input until `f` raises, and `recurse(f)` feeds each output back into `f`

## [05]-[FAILURE]

Absence is an empty stream, an expected failure is `error` raised with a record, a defect carries `$__loc__`, and the entry converts once:
- `[g]` collects every problem a generator emits, `first(g)` stops at one, and `isempty(g)` decides without building a list
- `try` ends a generator at its first error, so `traverse(f)` wraps each element in its own `try` to collect every failure
- `try [f] catch {error: .}` keeps every output of `f` in an array, so `arrays` and `objects` split results from failures with no tag field
- `catch ((select(.kind? == "<kind>") | <handle>) // error)` handles one kind and rethrows the rest, as `error/0` raises `.`
- `error(null)` reaches `catch` as `null`, and `.kind?` reads an object error and emits nothing for a string error
- `tonumber` rejects whitespace and trailing text, and `toboolean` takes `"true"` and `"false"` alone, so `f? // error(...)` turns each into a decoder
- `null` is the identity of `+`, so `.n += 1` on a missing key and `.total += add(empty)` on a number need no `// 0`
- `halt_error($code)` writes a string raw with no newline and any other value as JSON, then exits with `$code`
- Uncaught errors exit 5, compile errors 3, and `-e` exits 1 on a last `false` or `null` and 4 on no output

```jq
include "order";
def traverse(f): map(try [f] catch {error: .}) | valid(.[] | objects.error) | map(.[]);
try (.counts | traverse(tonumber? // error({kind: "not_a_number", value: .})))
catch halt_error({invalid: 65}[.kind?] // 70)
```

## [06]-[EFFECTS]

jq has no effect system: modules hold pure defs, and one entry program reads inputs, arguments, environment, and time once:

| [INDEX] | [EFFECT]   | [FORM]                                                                                         |
| :-----: | :--------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | Documents  | `-n` with `reduce inputs as $x`, `input as $header`, `limit($n; inputs)` parsing only `$n`     |
|  [02]   | Huge array | `--stream -n` with `fromstream(1 \| truncate_stream(inputs))`, one element held at a time      |
|  [03]   | Values     | `$ARGS.named`, `$ARGS.positional`, `--slurpfile`, `--rawfile`, `$ENV`, `now`, `input_filename` |
|  [04]   | Output     | `@sh` lines for one `eval "$(jq -nr ...)"` quoting arrays as words, `--raw-output0`, `--seq`   |
|  [05]   | Taps       | `debug(msg)` writing `["DEBUG:", msg]` and `stderr` writing compact, both passing `.` on       |

```jq
reduce inputs as $o ({total: 0, held: []};
    .total += add($o.lines[] | .qty * .price)
    | (select($o.held) | .held[.held | length]) = $o.id)
| @sh "total=\(.total)", @sh "held=(\(.held))", @sh "stamp=\(now | todate)"
```

## [07]-[DENSITY]

jq has no macros, so tables of paths, generator literals, and one interpreting def replace repeated declarations:
- `fields` derives each path once through `path(...)` on `null`, so one table drives `decode` through `getpath` and `encode` through `setpath`
- `{os: ("linux", "darwin"), mode: ("debug", "release")} | select(. != {os: "darwin", mode: "debug"})` emits a matrix naming its excluded cells
- `(.[0] | keys_unsorted) as $c | ($c, (.[] | [.[$c[]]])) | format($fmt)` derives a header and renders `@csv`, `@tsv`, or `@sh` by value
- `(.a, .lines[].price) |= f`, `(.. | strings) |= trim`, `(.[] | select(p)) |= empty`, `del(.[$ks[]])` act on every path named
- `INDEX(.id)` builds a lookup (stringified keys, last row wins), and `JOIN($idx; .[]; .ref | tostring; add)` joins on it
- `sort_by(.a, .b)` and every `_by` builtin take a key tuple, `capture` parses into a record, `sub` reads groups as `"\(.name)"`
- Format strings (`@sh`, `@csv`, `@tsv`, `@json`, `@uri`, `@urid`, `@base64d`) apply to each interpolation, never the template

```jq
def fields: null | {name: path(.user.name), zip: path(.addr.zip), qty: path(.lines[0].qty)};
def decode: . as $in | fields | map_values(. as $p | $in | getpath($p));
def encode: . as $in | reduce (fields | to_entries[]) as {$key, $value} (null; setpath($value; $in[$key]));
```

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                           | [REBUILD]                                                          |
| :-----: | :---------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Constructor def per record, field list declared per shape         | `{$sku, $qty}` at call site, type derived from one sample          |
|  [02]   | Validator per shape repeating its raise and copying tag list      | One `valid(problems)`, rule `tag` running the eliminator           |
|  [03]   | Def wrapping one operator or builtin (`def on(p; f): p \|= f`)    | Operator or builtin at call site                                   |
|  [04]   | Getter and setter defs per field                                  | Path expression, or one `fields` table for `getpath` and `setpath` |
|  [05]   | `elif` arms, each a hand-written predicate over shared fields     | Rule rows of `when` sets read by `first(rules \| select(...))`     |
|  [06]   | Tag `if` chains per consumer, flag fields switching a computation | Flag as a sum tag, one eliminator, consumers passing closures      |
|  [07]   | `if type == "array" then f elif ...` per node                     | `(arrays \| f), (objects \| g), (scalars \| h)`                    |
|  [08]   | `if c then f else . end`, `if c then .a = v end`                  | `select(c) \|= f`, `(select(c) \| .a) = v`                         |
|  [09]   | `if c then "", x else empty end`                                  | `select(c) \| "", x`                                               |
|  [10]   | `select(p)` and `select(p \| not)` recomputed per consumer        | One `bucket(p)` read by both consumers                             |
|  [11]   | `// []` or `// 0` sentinel, then `!= []` and `== []` guards       | `empty` for absence, `null` as `+` identity, `isempty`, `first`    |
|  [12]   | `def f($n)` recursion carrying a counter                          | Local arity-0 def threading `.`, or `until`, `limit`, `range`      |
|  [13]   | `.[$k] += [$x]` or `[.[], $x]` growing a fold                     | `.[$k][.[$k] \| length] = $x`, `. + [$x]` on state                 |
|  [14]   | `map` over object, then `from_entries` rebuilding keys            | `map_values(f)`, `with_entries(f)`                                 |
|  [15]   | `error("bad qty: \(.)")` on first problem                         | Problem records through `valid`, `traverse(f)` reporting each      |
|  [16]   | `2>/dev/null \|\| true` around jq                                 | `catch` per `kind` inside program, `halt_error($code)`             |
|  [17]   | Shell loop starting jq per item, separate runs per output         | One `jq -n` over `inputs` emitting `@sh` lines                     |
