# [GENERATED]

`Arbitrary` (`effect`) derives shrinking generators from schemas, `@effect/vitest` registers property tests, and `TestSchema.Asserts` validates decoding, encoding, construction, AST equality, generation, and round trips.

## [01]-[CHECKS]

`it.prop` and `it.effect.prop` accept a title, schema or arbitrary inputs, a callback, and Vitest options containing `arbitrary: CheckOptions`:

```ts
const Inputs = {
    events: Schema.Array(OrderEvent).check(Schema.isMinLength(1), Schema.isMaxLength(10)),
    customer: Customer,
};

it.effect.prop(
    'omits customer name from serialized ledger',
    Inputs,
    Effect.fnUntraced(function* ({ events, customer }) {
        const ledger = events.reduce((state, event) => Ledger.apply(state, event, customer), Ledger.empty);
        const json = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))(ledger);
        assert.notInclude(json, customer.name);
    }),
    { arbitrary: { seed: 2026, runs: 300 } },
);
```

`OrderEvent` and `Customer` are schemas and `Ledger` is the module under test:
- Inputs accept a tuple or record joined via `Arbitrary.all` at registration, failing file load if any schema is underivable
- `it.prop` runs synchronously returning `boolean | void` (`false` or throw falsifies; other returns throw `TypeError`)
- `it.effect.prop` falsifies on `false`, typed failure, throw, or defect while propagating interruptions
- Each evaluation runs in its own scope; inside `layer(L)`, evaluations share `L` unless `{ buildPerTest: true }` builds `L` per evaluation
- Timeouts interrupt generation, evaluation, and shrinking except synchronous callbacks that never yield
- `Arbitrary.checkEffect` outside tests returns a `CheckResult`, requiring explicit `true` to pass while letting defects and interruptions propagate

`CheckOptions` configures each run:

| [INDEX] | [OPTION]      | [DEFAULT]             | [EFFECT]                                          |
| :-----: | :------------ | :-------------------- | :------------------------------------------------ |
|  [01]   | `runs`        | 100                   | Passing evaluations required                      |
|  [02]   | `size`        | 10                    | Maximum complexity scale reached on final run     |
|  [03]   | `maxDiscards` | `max(100, 10 × runs)` | Rejected draws allowed before `Exhausted`         |
|  [04]   | `maxShrinks`  | 100                   | Shrink candidates evaluated after first failure   |
|  [05]   | `seed`        | Drawn from `Random`   | Master seed governing draws                       |
|  [06]   | `concurrency` | 1                     | Concurrent evaluations before sequential shrink   |
|  [07]   | `replay`      | None                  | Recorded falsification token ignoring all options |

- `Arbitrary.configureGlobal({ check, sample })` overrides process defaults except `replay`
- Keep properties deterministic without mutating inputs; shrinking and replay re-evaluate drawn values without cloning

## [02]-[GENERATORS]

`Arbitrary` (`effect`) combinators compose shrinking generators:

| [INDEX] | [MEMBER]                                | [DRAWS]                               | [SHRINKS]                              |
| :-----: | :-------------------------------------- | :------------------------------------ | :------------------------------------- |
|  [01]   | `schema(S)`, `schema(S, { shrink })`    | Decoded `Type` of `S` with all checks | Schema-derived or custom `shrink` tree |
|  [02]   | `Constant(value)`                       | Fixed value, never cloned             | None                                   |
|  [03]   | `array(item, { minLength, maxLength })` | Bounded length scaling with `size`    | Dropped blocks then element shrinks    |
|  [04]   | `all(tuple)`, `all(record)`             | Composite value of input shape        | One member at a time                   |
|  [05]   | `map(f)`                                | Transformed value                     | Source candidates mapped through `f`   |
|  [06]   | `filter(p)`, `filterMap(f)`             | Accepted value, discarding rejects    | Accepted candidates alone              |
|  [07]   | `flatMap(f)`                            | Dependent generator chosen by draw    | Source value then dependent value      |
|  [08]   | `sampleEffect(a, options)`              | `count` draws (10 default)            | None                                   |

Generation rules:
- Constructive checks (`isBetween`, `isInt`, `isMinLength`, `isMaxLength`, `isPattern`) guide draws; other checks filter against `maxDiscards`
- Keep `Arbitrary.flatMap` callbacks synchronous and deterministic; shrinking and replay re-invoke them
- Early attempts bias toward bounds, hostile strings (`''`, `'\0'`, `'__proto__'`, `'constructor'`, lone surrogates, `'😀'`), and null prototypes
- Map `structuredClone` over drawn records when plain `Object.prototype` is required
- Union members receive uniform draw weight; include a `Schema.Literals` member to boost targeted corner cases

## [03]-[PATTERNS]

`Schema.isPattern` and pattern checks (`isAscii`, `isUUID`, `isULID`, `isStartingWith`, `isEndingWith`, `isIncluding`) compile constructive generators when syntax permits, falling back to filtering otherwise:

| [INDEX] | [SYNTAX]                                                                        | [GENERATION] |
| :-----: | :------------------------------------------------------------------------------ | :----------- |
|  [01]   | Literals, `.`, classes and ranges, `\d`, `\w`, `\s` and negations               | Constructive |
|  [02]   | `\n`, `\t`, `\xHH`, `\uHHHH`, `\u{H}`, `\cX`                                    | Constructive |
|  [03]   | `*`, `+`, `?`, `{m}`, `{m,}`, `{m,n}`, lazy quantifiers                         | Constructive |
|  [04]   | `(...)`, `(?:...)`, `(?<name>...)`, `\|`, `^`, `$`                              | Constructive |
|  [05]   | Flags `i`, `m`, `v`                                                             | Filter alone |
|  [06]   | `\p{...}`, `\P{...}`, `\k<name>`, `\1`, lookaround, `\b` and `\B` outside class | Filter alone |

- Unanchored patterns add printable ASCII around matches; patterns without flag `u` draw BMP code points alone
- Lengths cap at `max(minLength, shortest match, size)` within `maxLength`; exhausted filter-only patterns report `UnsupportedPattern`

## [04]-[SHRINKING]

Shrinking explores up to `maxShrinks` candidates keeping smaller inputs that fail with the same failure class (`false` vs failed effect):
- Rejected candidates and opposite-class failures spend budget; results are the smallest found within budget, never a proven minimum
- Every shrunk candidate satisfies all schema checks and filters; union values try cheaper members first
- Override shrinking via `Arbitrary.schema(S, { shrink })` with a synchronous deterministic callback validated by `S`

## [05]-[REPLAY]

Falsifications print the shrunk input, failure cause, and replay token:

```text
Property falsified after <runs> run(s) and <shrinks> shrink(s)
Shrunk input: <value>
Failure: <returned false | Cause>
Replay: [<0 or 1>,"<seed>",<attempt>,<size>,[<shrink path>],"<ReturnedFalse | PropertyError>"]
```

Convert counterexamples into permanent regression cases:
1. Run the failing test with `{ arbitrary: { replay: '<token>' } }` via `vitest run <file> -t '<title>'` to inspect the shrunk input
2. Add a named `it.effect` or `it.effect.each` case containing the literal counterexample and verify it fails before fixing
3. Remove `replay` (tokens fail `PropertyPassed` once fixed) and raise coverage of that input class via bounds, patterns, or literal unions
4. Fix defect until both named regression test and property check pass

## [06]-[SCHEMA_ASSERTS]

`new TestSchema.Asserts(S)` (`effect/testing`) covers construction, codecs, AST structure, generation, and round trips:

| [INDEX] | [MEMBER]                                      | [CHECKS]                                                             |
| :-----: | :-------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `decoding({ parseOptions }).succeed` / `fail` | Unknown input decodes to expected `Type` or fails with exact message |
|  [02]   | `encoding({ parseOptions }).succeed` / `fail` | `Type` encodes to expected `Encoded` or fails with exact message     |
|  [03]   | `make(options).succeed` / `fail`              | `Schema.make` constructs expected value or fails with exact message  |
|  [04]   | `verifyRoundTrip(options)` / `Effect`         | Encoded arbitrary values decode equal via `Schema.toEquivalence(S)`  |
|  [05]   | `arbitrary().verifyGeneration(options)`       | Drawn values satisfy `Schema.is(S)` synchronously (20 runs default)  |
|  [06]   | `Asserts.ast.fields.equals(a, b)`             | Own enumerable struct field ASTs match deeply                        |
|  [07]   | `Asserts.ast.elements.equals(a, b)`           | Tuple element ASTs match deeply                                      |

- `decoding`, `encoding`, and `make` expose `*Effect` variants (`succeedEffect`, `failEffect`) keeping schema service requirements in context
- `verifyRoundTrip` and `verifyRoundTripEffect` (100 runs default) shrink failing codecs and print replay tokens, passing defects unshrunk
