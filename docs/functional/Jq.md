# [JQ]

Expression-oriented jq 1.8: generators as the list monad, path expressions as optics, closures as parameters, and modules as namespaces.

## [01]-[SHAPES]

Objects are products, a `kind` tag closes a sum, and a def exists only to refine a shape, eliminate a sum, or name a path other code reuses:
- `{$sku, $qty, $price}` builds a record from bound names and `$defaults * .` fills defaults deeply, so constructor defs and field lists go
- `{$k: v}` keys a member by the string `$k` holds, and `{a: x // y, n: 1 + $m}` takes any operator expression as a member value
- One generic def replaces a def per shape: tag and payload variants take one `kind` eliminator, field variants one path table, keyed rows one `INDEX`
- `{os: ("a", "b"), arch: ("c", "d")}` emits every combination, and `{rule: "tag", path: path(p)}` one object per failing path, none when `p` is empty
- `(x | error), .` raises before `.` emits, so `valid(problems)` returns its input unchanged or raises one record holding every problem
- `delivery(pickup; ship)` eliminates through disjoint `select` arms, where a new case fails stale callers by arity and `delivery(.; .)` tests tags
- `.[]`, `..`, `select`, `//`, `first`, `limit`, `getpath`, and slices keep path tracking, and `reduce`, `foreach` state, and `last(f)` drop it
- Path expressions and defs returning one serve reads, `path`, `|=`, `del`, and `pick` (`null` filling skipped slots), so accessor defs go
- `getpath($p, $q)` emits one value per path, `paths(f)` emits each path whose value passes `f`, and `.a.[]` and `.a.["k"]` chain after a dot
- `p = v` and `p += v` evaluate `v` once at `.` and yield one result per output, setting or combining every path of `p`
- `p |= f` runs `f` at each path value, keeps its first output, and deletes that path on `empty`
- `walk((arrays | unique), objects, (scalars | type))` derives a type from a sample, and `inside` tests one derived type against another
- Under `have_literal_numbers`, number literals keep their text through `tojson`, comparison, `abs`, `length`, and unary `-` until arithmetic runs

```jq
def valid(problems): ([problems] | select(length > 0) | error({kind: "invalid", problems: .})), .;
def delivery(pickup; ship): .delivery | (select(.kind == "pickup") | pickup), (select(.kind == "ship") | ship);
valid(
    {rule: "nonempty", path: path(.lines | select(length == 0))},
    {rule: "positive", path: path(.lines[]? | select(.qty <= 0).qty)},
    {rule: "tag", path: path(select(isempty(delivery(.; .))).delivery.kind)}
)
```

## [02]-[FUNCTIONS]

Defs are keyed by name and arity with `.` as implicit subject, so every def composes by `|` and its output count is part of its type:

| [INDEX] | [FORM]          | [MEANING]                                                                                     |
| :-----: | :-------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `def f(g)`      | Closure rerun at callee input per use, so `tally(.kind)` reads each element's own `.kind`     |
|  [02]   | `def f($x)`     | `def f(x): x as $x`, run once at caller input, body running per emitted value                 |
|  [03]   | `def f(xs)`     | Variadic: `[xs]` collects a stream argument, as `valid(<rule>, <rule>)`                       |
|  [04]   | `f/1` and `f/2` | Overload by arity: general def with defaulting overloads, as `tally`, `add`, `INDEX`          |
|  [05]   | Output count    | Total defs emit one value, partial defs emit `empty`, generators emit many, none emits `null` |

```jq
def tally(stream; key): reduce stream as $x ({}; ($x | key | tostring) as $k | .[$k] += 1);
def tally(key): tally(.[]; key);
```

Signature rules:
- `as $x` binds a value read twice or after `.` changes, and every other value flows through `|`
- Bindings take the whole operator expression to their left, so `. + 2 as $x | f` binds `. + 2` and `-1 as $x | f` binds `-1`
- Closures bind names in caller scope and run at callee input, so a callee hands a closure data through `.` alone, as `$x | key`
- `f("a", "b"; 1, 2)` over `def f($a; $b)` emits 4 results with the first argument varying slowest, so `$` parameters form products
- `map(f)` returns an array from either container, `map_values(f)` keeps keys, takes the first output, and drops a member on `empty`
- Self-calls run in constant stack when returning last with no closure over their own frame, so `def r: ., (f | r)` stays flat and `f($n - 1)` grows

## [03]-[BRANCHING]

Each decision takes the narrowest form that decides it:

| [INDEX] | [DECIDES]    | [FORM]                                                                                                           |
| :-----: | :----------- | :--------------------------------------------------------------------------------------------------------------- |
|  [01]   | Key to value | `{left: ":-", right: "-:"}[$k] // error({kind: "unknown", $k})`, `getpath([$os, $cpu])`                          |
|  [02]   | First rule   | `first((select(p) \| x), (select(q) \| y), z)`, `first(rules \| select(<match>)).then`, `[rules \| ...]` for all |
|  [03]   | Type         | `(arrays \| f), (objects \| g), (scalars \| h)`, disjoint type filters emitting one arm                          |
|  [04]   | Shape        | `. as [$k, $v] ?// {key: $k, value: $v} \| ...`                                                                  |
|  [05]   | Membership   | `IN("a", "b")`, `IN($ctx[.key]; .value[])`, `any(.tags[]; startswith("x"))`, `. - [""]` dropping literals        |
|  [06]   | Conjunction  | `all(.qty > 0, .sku != null; .)` over predicate stream, `any(...; .)` as disjunction                             |
|  [07]   | Update       | `select(c) \|= f`, `(select(c) \| .a) = v`, `first((.a \| select(p)), .b) \|= f` at first match, passing `.` on  |
|  [08]   | Presence     | `select(c) \| "", x` emitting both or none, `(select(c) \| x) // y` one or other                                 |

```jq
def rules:
    {when: {os: ["linux"], host: ["ci"]}, then: "full"},
    {when: {os: ["darwin", "windows"]}, then: "native"},
    {when: {}, then: "skip"};
def decide($ctx): first(rules | select(all(.when | to_entries[]; IN($ctx[.key]; .value[])))).then;
```

Branch rules:
- Arm order under `first` sets priority, `first({a: x, b: y}[$keys[]?] // z)` follows `$keys` order, and an unconditional last arm makes it total
- `a // b` emits every truthy output of `a`, else `b`, and raises errors from `a`, so `false` counts as absent and `first(a | values, b)` keeps it
- `[]`, `{}`, `""`, and `0` are truthy, so `select(.xs)` tests presence and `select(.xs | length > 0)` treats an empty array as absent
- `IN(xs; s)` tests overlap and `$a - $b` removes rows, each comparing every pair, and `INDEX(.id)` or an object keyed by id reads rows as `.[$ids[]]`
- Negative repeat counts yield `null`, so `"0" * ($w - length) + .` pads left to width `$w`, `. + " " * ($w - length)` right, and longer strings pass
- `?//` retries the next pattern on a destructuring or body error, binds unmatched variables to `null`, matches no literals, and raises the last error

## [04]-[ITERATION]

Pipes over generators form the list monad (`|` binds, `,` concatenates, `empty` is zero, `select` filters), and consumers fold, scan, unfold, and stop them:

| [INDEX] | [SHAPE]   | [FORM]                                                                                                                 |
| :-----: | :-------- | :--------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Fold      | `reduce .[] as {$sku, $qty} ({}; .[$sku] += $qty)`, `add(g)`, patterns and `?//` in the binding                        |
|  [02]   | Scan      | `foreach g as $x (init; update; extract)`, `extract` emitting zero or more values per step                             |
|  [03]   | Unfold    | `recurse(f; cond)`, `while(cond; f)`, `until(cond; f)`, `range($from; $upto; $by)`, `repeat(f)`                        |
|  [04]   | Stop      | `first`, `last`, `nth`, `limit`, `skip`, `isempty`, `any(g; p)`, `all(g; p)`, `label $out \| ... break $out`           |
|  [05]   | Zip       | `[$a, $b] \| transpose` padding with `null`, pairs as `[.[:-1], .[1:]] \| transpose`                                   |
|  [06]   | Window    | `[range(0; length; $n) as $i \| .[$i:$i + $n]]` chunking, `range(length - $n + 1)` sliding                             |
|  [07]   | Group     | `_by` builtins on a key tuple (`.a, .b`), `INDEX(group_by(f)[]; .[0] \| f)` by group key, `.[$k] //= $x` keeping first |
|  [08]   | Structure | `walk(f)` bottom-up, `path(.. \| scalars)` per leaf, as `paths(scalars)` drops `null` and `false` leaves               |

```jq
def fix(f): [., f] | until(.[0] == .[1]; .[1] | [., f]) | .[0];
def reach(next): [[], unique] | until(last == []; [add, ([last[] | next] | unique) - add]) | first;
def within($cap): [label $out | foreach .[] as $x (0; . + $x.qty; (select(. > $cap) | break $out), $x)];
```

Iteration rules:
- Stages per element share one collect (`[.[] | f | g]`), fields render where built (`{ids: map(.id) | join(",")}`), and `sort_by` or `max` adds one
- `limit($n; g)` and `skip($n; g)` raise on a negative `$n`, `limit(0; g)` runs nothing, and `last(empty)` and `nth($n; empty)` emit nothing
- `reduce` and `foreach` keep the last output of an update as state and reset it to `null` on `empty`, and `foreach` extracts every output
- `reduce` owns its state, so `. + [$x]` and `=` through key and index paths (`(.[$k] | .[length]) = $x`) write in place
- `|=` and `+=` hold the old value at their path, and `. as $s`, `[.[], $x]`, and an extracted `foreach` state hold the state, so folds turn quadratic
- `[tostream | select(length == 2)] - [$old | tostream | select(length == 2)]` lists leaves added or changed, dropping `[path]` closing events
- Groups destructured by key (`as {$paid, $open}`) feed every consumer from one pass, and an absent group is `null`, which `[]?` reads as no rows
- `break` out of `reduce` discards the accumulator, so `within` stops a `foreach` under `label` and keeps what it emitted
- `recurse(f)` feeds each output back into `f`, `repeat(f)` reruns `f` on one input until it raises, and `reach` expands each graph node once

## [05]-[FAILURE]

Absence is an empty stream, an expected failure is `error` raised with a record, a defect carries `$__loc__`, and the entry converts once:
- `[g]` collects every problem a generator emits, `first(g)` stops at one, and `isempty(g)` decides without building a list
- `try` ends a generator at its first error, so `traverse(f)` wraps each element in its own `try` to collect every failure
- `try [f] catch {error: .}` keeps every output of `f` in an array, so `arrays` and `objects` split results from failures with no tag field
- `catch ((select(.kind? == "<kind>") | <handle>) // error)` handles one kind and rethrows the rest, as `error/0` raises `.`
- `error(null)` reaches `catch` as `null`, and `.kind?` reads an object error and emits nothing for a string error
- `error({kind: "defect", at: $__loc__})` records the `file` and `line` of the raise, so a broken invariant names its def without a message string
- Optional text is an empty stream: `add(.a, (.b | values | ":\(.)"))` drops absent parts, and `[(.xs[] | f) // "none"] | join(",")` fills empty lists
- `tonumber` rejects whitespace, `toboolean` all but `true`/`false`, `fromdate` fractions, so `f? // error(...)` decodes, `select(tonumber?)` filters
- `trim`, `ltrimstr`, `rtrimstr`, and `trimstr` raise on a non-string, so `(.. | strings) |= trim` reaches strings alone
- `null` is the identity of `+`, so `.n += 1` on a missing key needs no `// 0`, and `add(0, g)` keeps an empty sum a number
- `halt_error($code)` writes a string raw with no newline and any other value as JSON, then exits with `$code`, and `halt_error/0` exits 5
- Uncaught errors exit 5, compile errors 3, usage and system errors 2, and `-e` exits 1 on a last `false` or `null` and 4 on no output

```jq
def traverse(f):
    map(try [f] catch {error: .})
    | (map(objects.error) | select(length > 0) | error({kind: "invalid", problems: .})), map(arrays[]);
try (.counts | traverse(tonumber? // error({kind: "not_a_number", value: .})))
catch halt_error({invalid: 65}[.kind?] // 70)
```

## [06]-[EFFECTS]

jq has no effect system: modules hold pure defs, and one entry program reads inputs, arguments, environment, and time once:

| [INDEX] | [EFFECT]   | [FORM]                                                                                                          |
| :-----: | :--------- | :-------------------------------------------------------------------------------------------------------------- |
|  [01]   | Documents  | `-n` with `reduce inputs as $x`, `input as $header`, `limit($n; inputs)` parsing only `$n`                      |
|  [02]   | Huge array | `--stream -n` with `fromstream(1 \| truncate_stream(inputs))`, one element held at a time                       |
|  [03]   | Arguments  | `--arg`, `--argjson`, `--slurpfile`, `--rawfile` as `$name` and `$ARGS.named`, `--args`, `--jsonargs`           |
|  [04]   | Context    | `$ENV.NAME`, `now`, `input_filename`, `input_line_number`, `$__loc__`, `$JQ_BUILD_CONFIGURATION`                |
|  [05]   | Output     | `-r` lines, `@sh` lines for `eval "$(jq -nr ...)"`, `--raw-output0`, `-j`, `--seq`, `-c`, `--indent 0`, `--tab` |
|  [06]   | Taps       | `debug(msg)` writing `["DEBUG:", msg]` and `stderr` writing raw, both passing `.` on                            |

```jq
reduce inputs as $o ({total: 0, held: []};
    .total += add($o.lines[] | .qty * .price)
    | (select($o.held).held | .[length]) = $o.id)
| @sh "total=\(.total)", @sh "held=(\(.held))", @sh "stamp=\(now | todate)"
```

Effect rules:
- Values a caller can change enter as arguments (`--argjson n "${top}"`, `--arg since "${day}"`) or the environment (`$ENV.NAME`)
- `--args` and `--jsonargs` take every later word as `$ARGS.positional`, so input files precede them and the program reads its operands from `-n`
- `$ARGS.named` holds every named argument as one object, reaching names that are no jq identifier and tagging a row as `. + $ARGS.named`
- `$ENV` snapshots the environment at start and `env` reads it per call, so `$ENV.NAME // error(...)` decodes a required variable once
- `--raw-output0` ends each string with NUL for `xargs -0` and `mapfile -d ''`, and raises on a string holding NUL
- `--seq` frames each output with RS and reads RS-framed input, skipping a broken text to the next RS
- `--stream-errors` turns a parse failure into a `[<message>, <path>]` event, so a streaming program reports where a broken document stops
- `input_filename` names the file of the current input, `null` on stdin, so one `-n` program over many files tags each row by source
- `--indent 0` keeps one member per line with no indent, and `-c` writes one value per line

## [07]-[DENSITY]

jq has no macros, so tables of paths, generator literals, and one interpreting def replace repeated declarations:
- `fields` derives each path once through `path(...)` on `null`, so one table drives `decode` through `getpath` and `encode` through `setpath`
- `(.[0] | keys_unsorted) as $c | ($c, (.[] | [.[$c[]]])) | format($fmt)` derives a header and renders `@csv`, `@tsv`, or `@sh` by value
- `(.a, .lines[].price) |= f`, `(.. | strings) |= trim`, `.[] = v`, `{$sku, $qty} | map_values(f)`, `del(.[$ks[]])` act on every path named
- `INDEX(.id)` builds a lookup (stringified keys, last row wins), and `JOIN($idx; .[]; .ref | tostring; add)` joins on it
- Assignments (`.[k] = v`, `+=`, `//=`) and `INDEX(f)` copy the object per insert when the key leaves a backtrack point (`,`, `//`, `first`, `join`)
- Keys with a backtrack point bind first (`(k) as $k | .[$k] = v`) or go through `setpath`
- `first(([60, "m %Ss"], [1, "s"]) as [$n, $f] | select(. >= $n) | "\(. / $n | floor)\(strftime($f))")` shares one body, as `%-M` fails on Windows
- `capture` parses named groups into a record, an outer group keeping the whole match, and `sub` and `gsub` read them as `"\(.name)"`
- `scan($re; $flags)` streams every match, `splits($re; $flags)` every piece between matches, and `index`, `indices`, and slices count code points
- `"\(x)"` writes strings raw and other values as JSON, and a format before it (`@sh`, `@json`, `@uri`, `@csv`) converts each interpolation alone
- `@urid` and `@base64d` decode what `@uri` and `@base64` encode, and `@html` escapes markup characters
- `import "<m>" as m` qualifies defs as `m::f`, `include` splices them, and `modulemeta` lists their `defs`
- Every top-level def of a module is public, so a def serving one other nests inside it (`def outer: def step: ...; ...;`)
- `{search: "./"}` import metadata resolves a module beside the importing file, so a program runs from any directory without `-L`
- `import "<data>" as $d` binds `$d` and `$d::d` to an array of the file's documents, so lookup tables stay JSON data
- Comment lines ending in `\` continue onto the next line, so `# \` above `exec jq --args -nf -- "$0" "$@"` runs a file as its own jq program

```jq
def fields: null | {name: path(.user.name), zip: path(.addr.zip), qty: path(.lines[0].qty)};
def decode: . as $in | fields | map_values(. as $p | $in | getpath($p));
def encode: . as $in | reduce (fields | to_entries[]) as {$key, $value} (null; setpath($value; $in[$key]));
```

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                           | [REBUILD]                                                            |
| :-----: | :---------------------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Constructor, getter, or setter def per record or field            | `{$sku, $qty}` and paths at call site, or one `fields` table         |
|  [02]   | Def or field copying owner data (`raw`, `count: (.xs \| length)`) | Owner read in place, through `pick(p)`, `del(p)`, or `$defaults * .` |
|  [03]   | Record built only to pass arguments into one def (`$opts`)        | Arity overloads for defaults, `$` parameters for values              |
|  [04]   | Validator per shape, `error("bad qty: \(.)")` on first problem    | Problem records through one `valid`, `traverse(f)` reporting each    |
|  [05]   | Def wrapping one builtin, or taking an arm left empty             | Builtin or body at its call site                                     |
|  [06]   | `elif` arms, each a hand-written predicate over shared fields     | Rule rows of `when` sets read by `first(rules \| select(...))`       |
|  [07]   | Tag `if` chains per consumer, flag fields switching a computation | Flag as a sum tag, one eliminator, consumers passing closures        |
|  [08]   | Name or tag interpolated into a flag or regex (`"--\(.kind)"`)    | Row field stating the value (`flag: "--step"`)                       |
|  [09]   | `if type == "array"`, `if c then f else . end`, `else empty end`  | `(arrays \| f), (scalars \| g)`, `select(c) \|= f`, `select(c) \| x` |
|  [10]   | `select(p)` and `select(p \| not)` recomputed per consumer        | `map(select(p)) as $hits`, `. - $hits`, or `reduce` to `first(...)`  |
|  [11]   | Sentinel (`// []`, `// 0`) or emptiness guard per consumer        | `empty`, `add(0, g)`, `[g // "none"]`, `(.x \| values \| f) // y`    |
|  [12]   | Program spanning lines inside `"\(...)"`                          | `x \| f \| "text \(.)"`                                              |
|  [13]   | `def f($n)` recursion carrying a counter                          | Local arity-0 def threading `.`, or `until`, `limit`, `range`        |
|  [14]   | `map` then `from_entries`, `[f] \| add`, `[f][$n:]`               | `map_values(f)` or `with_entries(f)`, `add(f)`, `[skip($n; f)]`      |
|  [15]   | `sub` trim, `ltrimstr(s) \| rtrimstr(s)`, `gsub` URL decode       | `trim`, `ltrim`, `trimstr(s)`, `@urid`                               |
|  [16]   | Width, count, window, or name as a literal in the program         | `--argjson n`, `--arg`, `$ENV.NAME`, or a value the input holds      |
|  [17]   | `2>/dev/null \|\| true` around jq                                 | `catch` per `kind` inside program, `halt_error($code)`               |
|  [18]   | Shell loop starting jq per item, separate runs per output         | One `jq -n` over `inputs` emitting `@sh` lines                       |
