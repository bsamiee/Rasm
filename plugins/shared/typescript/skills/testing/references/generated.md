# [GENERATED]

Schemas state what inputs a property holds for, so their checks double as generators.

## [01]-[CHECKS]

`it.prop` and `it.effect.prop` take schemas or arbitraries by name and a callback that asserts or returns `false`:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Schema } from 'effect';

const Line = Schema.Struct({ sku: Schema.NonEmptyString, cents: Schema.Natural });
const LineJson = Schema.fromJsonString(Schema.Array(Line));

it.effect.prop(
    'lines survive their JSON form',
    { lines: Schema.Array(Line).check(Schema.isMaxLength(10)) },
    Effect.fnUntraced(function* ({ lines }) {
        assert.deepStrictEqual(yield* Effect.flatMap(Schema.encodeEffect(LineJson)(lines), Schema.decodeEffect(LineJson)), lines);
    }),
    { arbitrary: { runs: 300 } },
);
```

- Inputs join at registration, so a schema without a generator fails its file at load
- `it.effect.prop` counts a typed failure, throw, or defect as falsified and passes an interruption on
- Every evaluation has its own scope and shares services of an enclosing `layer`, built per evaluation under `buildPerTest: true`
- Inputs stay unmutated and properties deterministic, as shrinking and replay run one draw again
- `Arbitrary.checkEffect` runs a property outside a test and returns a `CheckResult`

`CheckOptions` sets each run, and `Arbitrary.configureGlobal({ check, sample })` sets every run of a process:

| [INDEX] | [OPTION]      | [EFFECT]                                            |
| :-----: | :------------ | :-------------------------------------------------- |
|  [01]   | `runs`        | Passing evaluations required                        |
|  [02]   | `size`        | Complexity draws grow to by the last run            |
|  [03]   | `maxDiscards` | Rejected draws before a check ends as `Exhausted`   |
|  [04]   | `maxShrinks`  | Candidates evaluated after a failure                |
|  [05]   | `seed`        | Fixed draws, otherwise seeded by `Random`           |
|  [06]   | `concurrency` | Evaluations run at once, with shrinking in sequence |
|  [07]   | `replay`      | One recorded failure, every other option ignored    |

## [02]-[GENERATORS]

Combinators keep shrinking of the generators they join:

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

- Range, length, and pattern checks guide draws, and any other check filters them against `maxDiscards`
- Early draws favor bounds, hostile strings (`''`, `'__proto__'`, lone surrogates), and records without a prototype
- Union members draw with equal weight, so a `Schema.Literals` member raises the share of a case worth hitting
- `structuredClone` mapped over records restores `Object.prototype`

## [03]-[PATTERNS]

Pattern checks (`isPattern`, `isUUID`, `isStartingWith`) generate matches from regular expression syntax:
- Literals, classes, ranges, escapes, quantifiers, groups, and alternation build a match directly
- Flags `i`, `m`, and `v`, property escapes, backreferences, lookaround, and `\b` filter draws, and exhaust on a rare match
- Unanchored patterns draw text around a match, and patterns without flag `u` draw code points of the basic plane

## [04]-[SHRINKING]

Shrinking keeps a smaller input that fails as the first one did, by `false` or by an error:
- Results are the smallest input found within `maxShrinks`
- Candidates satisfy every check and filter of their generator
- `Arbitrary.schema(S, { shrink })` replaces a schema's candidates with those a domain knows to be simpler

## [05]-[REPLAY]

Falsifications print the shrunk input, failure cause, and replay token:

```text
Property falsified after <runs> run(s) and <shrinks> shrink(s)
Shrunk input: <value>
Failure: <returned false | Cause>
Replay: [<0 or 1>,"<seed>",<attempt>,<size>,[<shrink path>],"<ReturnedFalse | PropertyError>"]
```

Counterexamples become permanent cases:
1. Run `vitest run <file> -t '<title>'` with `{ arbitrary: { replay: '<token>' } }` to see the shrunk input
2. Add an `it.effect` case holding that input as a literal, and see it fail
3. Fix the defect until both tests pass
4. Delete `replay`, as its token fails `PropertyPassed` once the defect is gone

## [06]-[SCHEMA_ASSERTS]

`TestSchema.Asserts` checks a schema by what it accepts, refuses, and returns unchanged:

```ts
import { it } from '@effect/vitest';
import { Effect, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

const Port = new TestSchema.Asserts(Schema.FiniteFromString.check(Schema.isInt(), Schema.isBetween({ minimum: 1, maximum: 65_535 })));

it.effect(
    'reads a port and refuses zero',
    Effect.fnUntraced(function* () {
        yield* Port.decoding().succeedEffect('443', 443);
        yield* Port.decoding().failEffect('0', 'Expected a value between 1 and 65535');
        yield* Port.verifyRoundTripEffect();
    }),
);
```

Members check one input or a drawn set:

| [INDEX] | [MEMBER]                                | [CHECKS]                                      |
| :-----: | :-------------------------------------- | :-------------------------------------------- |
|  [01]   | `decoding()`, `encoding()`, `make()`    | One input by its result or exact message      |
|  [02]   | `verifyRoundTrip(options)`              | Drawn values decode equal to what they encode |
|  [03]   | `arbitrary().verifyGeneration(options)` | Drawn values satisfy `Schema.is(S)`           |
|  [04]   | `Asserts.ast.fields.equals(a, b)`       | Struct fields hold matching ASTs              |
|  [05]   | `Asserts.ast.elements.equals(a, b)`     | Tuple elements hold matching ASTs             |

- `succeedEffect`, `failEffect`, and `verifyRoundTripEffect` keep services a schema needs in context
