# [JQ]

Expression-oriented jq: generators as the list monad, path expressions as optics, closures as parameters, and modules as namespaces.

## [01]-[SHAPES]

Objects are products, a `kind` tag closes a sum, and one module owns each shape with its constructors, refinement, eliminator, and optics:
- `valid` is a refinement: identity on a conforming value, else one typed error holding every problem at its `path(...)`
- `delivery(pickup; ship)` eliminates the sum by one closure per case, so a new case changes its arity and stale callers fail compilation
- `.[]`, `..`, `select`, `if`, `//`, `first`, `limit`, `getpath`, and slices keep path tracking, `reduce` and `foreach` updates drop it
- `line($sku).qty += 1`, `del(line($sku))`, and `pick(line($sku))` reuse one path def, `pick` filling skipped slots with `null`
- `p = v` sets and `p += v` combines every path of `p` with `v`, which runs once at `.` and yields one result per output
- `p |= f` runs `f` at each path value, keeps its first output, and deletes that path on `empty`
- `schema` derives a type from a sample, `conforms` rejects a key or leaf type the sample lacks, and `$defaults * .` merges deeply
- `import "<m>" as m` qualifies defs as `m::f`, `include` splices them, and `import "<data>" as $d` binds `$d::d` to its documents
- Number literals keep full precision through `tostring`, `tojson`, and comparison until arithmetic converts them to doubles

```jq
def item($sku; $qty; $price): {$sku, $qty, $price};
def problems:
    (select(isempty(.lines[])) | {path: ["lines"], rule: "nonempty"}),
    (path(.lines[] | select(.qty <= 0).qty) | {path: ., rule: "positive"});
def valid: if isempty(problems) then . else error({kind: "invalid", problems: [problems]}) end;
def order($id; items): {$id, lines: [items], delivery: {kind: "pickup", store: "S-1"}} | valid;
def delivery(pickup; ship):
    .delivery | if .kind == "pickup" then pickup elif .kind == "ship" then ship
    else error({kind: "unmatched", tag: .kind, at: $__loc__}) end;
def ship($address): .delivery = {kind: "ship", $address};
def line($sku): .lines[] | select(.sku == $sku);
def total: add(.lines[] | .qty * .price) // 0;
def schema: walk(if type == "array" then unique elif type != "object" then type end);
def conforms($sample): schema | inside($sample | schema);
```

## [02]-[FUNCTIONS]

Defs are keyed by name and arity with `.` as implicit subject, so every def composes by `|` and its output count is part of its type:

| [INDEX] | [FORM]          | [MEANING]                                                                                     |
| :-----: | :-------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `def f(g)`      | Closure rerun at the callee's `.` per use, so `over(.max)` reads each element's own `.max`    |
|  [02]   | `def f($x)`     | `def f(x): x as $x`, run once at the caller's `.`, the body running per emitted value         |
|  [03]   | `def f(xs)`     | Variadic: `[xs]` collects a stream argument, as `order($id; item(...), item(...))`            |
|  [04]   | `f/1` and `f/2` | Overload by arity: one general def and thin defaults, as `add`, `any`, `INDEX`, `JOIN` pair   |
|  [05]   | `def f($opts)`  | `({size: 20} + $opts) as {$size, $from}` once a third orthogonal parameter appears            |
|  [06]   | Output count    | Total defs emit one value, partial defs emit `empty`, generators emit many, none emits `null` |

```jq
def tally(stream; key): reduce stream as $x ({}; .[$x | key | tostring] += 1);
def tally(key): tally(.[]; key);
def fold(init; step; stream): reduce stream as $x (init; [., $x] | step);
def on(lens; f): lens |= f;
def scaled($k): on(.lines[].price; . * $k);
def over(limit): map(select(.qty > limit));
def steps($by): def r: if . > 0 then ., (. - $by | r) else empty end; r;
```

Signature rules:
- Closures never see the callee's variables, so `fold` hands `step` an `[acc, x]` pair, and `scaled` applies `on` partially
- `item("a", "b"; 1, 2; 5)` emits 4 records with the first argument varying slowest, so `$` parameters form products
- `map(f)` returns an array from either container, `map_values(f)` keeps keys, takes the first output, and drops a member on `empty`
- Tail calls need the call last, no argument closing over its frame, and every generator left of it done, so `steps` runs flat and `f($n - 1)` grows

## [03]-[BRANCHING]

Each decision takes the narrowest form that decides it, and `if` stays for eliminators and one predicate choosing between 2 outputs:

| [INDEX] | [DECIDES]    | [FORM]                                                                                        |
| :-----: | :----------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | Key to value | `{left: ":-", right: "-:"}[$k] // error({kind: "unknown", $k})`, `getpath([$os, $cpu])`       |
|  [02]   | First rule   | `first(rules \| select(matches($ctx))).then` over a generator table, `[rules \| ...]` for all |
|  [03]   | Shape        | `. as [$k, $v] ?// {key: $k, value: $v} \| ...`                                               |
|  [04]   | Membership   | `IN("a", "b")`, `IN($ctx[.key]; .value[])`, `any(.tags[]; startswith("x"))`                   |
|  [05]   | Conjunction  | `all(.qty > 0, .sku != null; .)` over a predicate stream, `any(...; .)` as disjunction        |
|  [06]   | Emission     | `select(c) \| "", x` emitting both or none, `if c then f end` keeping `.` otherwise           |

```jq
def rules:
    {when: {os: ["linux"], host: ["ci"]}, then: "full"},
    {when: {os: ["darwin", "windows"]}, then: "native"},
    {when: {}, then: "skip"};
def matches($ctx): all(.when | to_entries[]; IN($ctx[.key]; .value[]));
def decide($ctx): first(rules | select(matches($ctx))).then;
```

Branch rules:
- Empty `when` sets hold vacuously, so a final catch-all row makes `decide` total
- `a // b` emits every truthy output of `a`, else `b`, so `false` counts as absent and a table holding booleans tests `has($k)`
- `?//` retries the next pattern when destructuring or the body errors, binds unmatched variables to `null`, and matches no literals

## [04]-[ITERATION]

Pipes over generators form the list monad (`|` binds, `,` concatenates, `empty` is zero, `select` guards), and loops become consumers:

| [INDEX] | [SHAPE]   | [FORM]                                                                                               |
| :-----: | :-------- | :--------------------------------------------------------------------------------------------------- |
|  [01]   | Fold      | `reduce .[] as {$sku, $qty} ({}; .[$sku] += $qty)`, patterns and `?//` in the binding                |
|  [02]   | Scan      | `foreach g as $x (init; update; extract)`, `extract` emitting zero or more values per step           |
|  [03]   | Unfold    | `recurse(f; cond)`, `while(cond; f)`, `until(cond; f)`, `range($from; $upto; $by)`, `limit($n; g)`   |
|  [04]   | Stop      | `first`, `nth`, `limit`, `skip`, `isempty`, `any(g; p)`, `all(g; p)`, `label $out \| ... break $out` |
|  [05]   | Zip       | `[$a, $b] \| transpose` padding with `null`, pairs as `[.[:-1], .[1:]] \| transpose`                 |
|  [06]   | Group     | `group_by(.a, .b)` sorting by a key tuple, `bucket(key)` hashing in first-seen order                 |
|  [07]   | Structure | `walk(f)` bottom-up, `(.. \| numbers) \|= f` top-down, `[tostream] - [$old \| tostream]` as a diff   |

```jq
def fix(f): def r: f as $next | if $next == . then . else $next | r end; r;
def distinct_by(f): [foreach .[] as $x ({}; .[$x | f | tojson] += 1; select(.[$x | f | tojson] == 1) | $x)];
def windows($n): [foreach .[] as $x ([]; (. + [$x])[-$n:]; select(length == $n))];
def chunks($n): [range(0; length; $n) as $i | .[$i:$i + $n]];
def bucket(key): reduce .[] as $x ({}; ($x | key | tostring) as $k | .[$k][.[$k] | length] = $x);
def partition(p): {"true": [], "false": []} + bucket(p);
def within($cap): [label $out | foreach .[] as $x (0; . + $x.qty; if . > $cap then break $out else $x end)];
```

Iteration rules:
- `reduce` and `foreach` keep the last output of an update as state, `foreach` extracting each, and reset the state to `null` on `empty`
- `reduce` owns its state, so `. + [$x]` and `=` through key and index paths (`.[$k][.[$k] | length] = $x`) write in place
- `|=` and `+=` through a nested path, `. as $s`, `[.[], $x]`, and a `foreach` emitting its state copy per step, turning folds quadratic
- `break` out of `reduce` discards the accumulator, so `within` stops a `foreach` under `label` and keeps what it emitted
- `repeat(f)` reruns `f` on the same input until an error, which suits `input`, where `recurse(f)` feeds each output back

## [05]-[FAILURE]

Absence is an empty stream, an expected failure is `error` raised with a record, a defect carries `$__loc__`, and the entry converts once:
- `[problems]` accumulates every failure, `first(problems)` short-circuits at one, and `isempty(problems)` decides with no list
- `try` ends a generator at its first error, so `traverse(f)` reports every failing element where `try {ok: map(f)} catch {err: [.]}` stops at one
- `error/0` raises `.`, so `catch` handles its own `kind` and `// error` rethrows the rest, and `error(null)` reaches `catch` as `null`
- `halt_error($code)` writes a string raw and any other value as JSON, then exits with `$code`
- Uncaught errors exit 5, compile errors 3, and `-e` exits 1 on a last `false` or `null` and 4 on no output

```jq
include "order" {search: "./lib"};
def qty: tonumber? // error({kind: "not_a_number", value: .});
def result(f): try {ok: f} catch {err: .};
def sequence: if any(.[]; has("err")) then {err: map(select(has("err")).err)} else {ok: map(.ok)} end;
def traverse(f): map(result(f)) | sequence;
def accepted: try valid catch ((objects | select(.kind == "invalid") | {rejected: .problems}) // error);
try ((.counts | traverse(qty)), (.orders | map(accepted))) catch halt_error(if type == "object" then 2 else 70 end)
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
import "order" as order {search: "./lib"};
reduce inputs as $o ({total: 0, held: []};
    .total += ($o | order::total)
    | if $o.held then .held[.held | length] = $o.id end)
| @sh "total=\(.total)", @sh "held=(\(.held))", @sh "stamp=\($ARGS.named.now | todate)"
```

## [07]-[DENSITY]

jq has no macros, so tables of paths, generator literals, and one interpreting def replace repeated declarations:
- `fields` reifies paths once, so one table drives `decode` and `encode`
- `{k: (a, b), j: (c, d)}` and `combinations` emit products, so `matrix` names its excluded cells alone
- `render($fmt)` derives its header and selects `@csv`, `@tsv`, or `@sh` by value through `format`
- `(.a, .lines[].price) |= f`, `(.. | strings) |= trim`, `(.[] | select(p)) |= empty`, `del(.[$ks[]])` act on every path named
- `INDEX(.id)` builds a lookup (stringified keys, last row wins), and `JOIN($idx; .[]; .ref | tostring; add)` joins on it
- `sort_by(.a, .b)` and every `_by` builtin take a key tuple, `capture` parses into a record, `sub` reads groups as `"\(.name)"`
- Format strings (`@sh`, `@csv`, `@tsv`, `@json`, `@uri`, `@urid`, `@base64d`) escape each interpolation, never the template

```jq
def fields: null | {name: path(.user.name), zip: path(.addr.zip), qty: path(.lines[0].qty)};
def decode: . as $in | fields | map_values(. as $p | $in | getpath($p));
def encode: . as $in | reduce (fields | to_entries[]) as {key: $k, value: $p} (null; setpath($p; $in[$k]));
def matrix: [{os: ("linux", "darwin"), mode: ("debug", "release")} | select(. != {os: "darwin", mode: "debug"})];
def render($fmt): (.[0] | keys_unsorted) as $cols | ($cols, (.[] | [.[$cols[]]])) | format($fmt);
def bytes(lens): add(lens) // 0;
def pad($w): tostring | ($w - length) * "0" + .;
```

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                           | [REBUILD]                                                     |
| :-----: | :---------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `elif` arms, each a hand-written predicate over shared fields     | Rule rows of `when` sets and one `matches($ctx)`              |
|  [02]   | Tag `if` chains per consumer, flag fields switching a computation | Flag as a sum tag, one eliminator, consumers passing closures |
|  [03]   | `select(p)` and `select(p \| not)` recomputed per consumer        | One `partition(p)` destructured once                          |
|  [04]   | `if c then "", x else empty end`                                  | `select(c) \| "", x`                                          |
|  [05]   | `// []` sentinel, then `!= []` and `== []` guards                 | `empty` for absence, `.[]?`, `isempty`, `first`, `//`         |
|  [06]   | `[.[].x[].size] \| add // 0` repeated, padding copied inline      | `bytes(lens)` and `pad($w)` in the owning module              |
|  [07]   | `def f($n)` recursion carrying a counter                          | Local arity-0 def threading `.`, or `until`, `limit`, `range` |
|  [08]   | `.[$k] += [$x]` or `[.[], $x]` growing a fold                     | `.[$k][.[$k] \| length] = $x`, `. + [$x]` on the state        |
|  [09]   | `map` over an object, then `from_entries` rebuilding keys         | `map_values(f)`, `with_entries(f)`                            |
|  [10]   | `error("bad qty: \(.)")` on the first problem                     | `[problems]` of records, `traverse(f)` reporting every one    |
|  [11]   | `2>/dev/null \|\| true` around jq                                 | `catch` per `kind` inside the program, `halt_error($code)`    |
|  [12]   | Shell loop starting jq per item, separate runs per output         | One `jq -n` over `inputs` emitting `@sh` lines                |
