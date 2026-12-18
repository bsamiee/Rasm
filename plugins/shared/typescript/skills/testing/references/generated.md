# [GENERATED]

Schemas state what inputs a property holds for, so their checks double as generators.

## [01]-[CHECKS]

`it.prop` and `it.effect.prop` take schemas or arbitraries by name and a callback that asserts or returns `false`:

```ts
import { assert, it } from '@effect/vitest';
import { Number, Schema } from 'effect';
import { pack } from './parcels.ts';

const Line = Schema.Struct({ sku: Schema.NonEmptyString, grams: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10 })) });

it.prop(
    'packs every line once and no parcel past its capacity',
    { lines: Schema.Array(Line).check(Schema.isMaxLength(20)), capacity: Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 30 })) },
    ({ lines, capacity }) => {
        const parcels = pack(lines, capacity);
        assert.sameDeepMembers(parcels.flat(), [...lines]);
        assert.isTrue(parcels.every((parcel) => Number.sumAll(parcel.map(({ grams }) => grams)) <= capacity));
    },
);
```

- Bounds sit where the rule starts to bite, as a capacity far above every sum passes for code that never splits
- Inputs join at registration, so a schema without a generator fails its file at load
- `it.effect.prop` counts a typed failure, throw, or defect as falsified and passes an interruption on
- Every evaluation has its own scope and shares services of an enclosing `layer`, built per evaluation under `buildPerTest: true`
- Inputs stay unmutated and properties deterministic, as shrinking and replay run one draw again
- `Arbitrary.checkEffect` runs a property outside a test and returns a `CheckResult`

Options go in `{ arbitrary }` after the callback, and `Arbitrary.configureGlobal({ check, sample })` sets them for a process:
- Fixed `seed` draws the same cases on every run, so it stays unset, and a failure's replay token reproduces its draw
- `runs` rises for a rare target, after a schema narrowed toward that target
- `size` bounds how complex draws grow by the last run
- `maxDiscards` ends a check as `Exhausted` once filters refuse too many draws, which a generator building valid values avoids
- `concurrency` runs evaluations at once, and shrinking stays in sequence
- `replay` runs one recorded failure and ignores every other option

## [02]-[GENERATORS]

Combinators keep shrinking of the generators they join:
- `map` builds a valid value from independent draws, and `flatMap` a draw that depends on an earlier one
- `filter` and `filterMap` discard what they refuse, so related inputs are constructed and filters stay for rare refusals
- Range, length, and pattern checks guide draws, and any other check filters them against `maxDiscards`
- Early draws favor bounds, hostile strings (`''`, `'__proto__'`, lone surrogates), and records without a prototype
- Union members draw with equal weight, so a `Schema.Literals` member raises the share of a case worth hitting
- `Constant(value)` passes one value uncloned to every evaluation, so a mutable value leaks between them
- `structuredClone` mapped over records restores `Object.prototype`
- `Arbitrary.sampleEffect(arbitrary, { count })` prints draws, showing whether a generator reaches the case its property names

Pattern checks (`isPattern`, `isUUID`, `isStartingWith`) generate matches from regular expression syntax:
- Literals, classes, ranges, escapes, quantifiers, groups, and alternation build a match directly
- Flags `i`, `m`, and `v`, property escapes, backreferences, lookaround, and `\b` filter draws, and exhaust on a rare match
- Unanchored patterns draw text around a match, and patterns without flag `u` draw code points of the basic plane

## [03]-[REPLAY]

Shrinking keeps a smaller input that fails as the first one did, by `false` or by an error. Falsifications print the smallest input found within `maxShrinks`, its cause, and a replay token:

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

Shrunk inputs satisfy every check and filter of their generator, and `Arbitrary.schema(S, { shrink })` replaces a schema's candidates with those a domain knows to be simpler.

## [04]-[SCHEMAS]

`TestSchema.Asserts` checks a schema's own checks and transformations by what they accept, refuse, and return unchanged:

```ts
import { it } from '@effect/vitest';
import { Effect } from 'effect';
import { TestSchema } from 'effect/testing';
import { Weight } from './weight.ts';

const weight = new TestSchema.Asserts(Weight);

it.effect(
    'reads grams from either unit and refuses a weight without one',
    Effect.fnUntraced(function* () {
        yield* weight.decoding().succeedEffect('1.5 kg', 1500);
        yield* weight.decoding().succeedEffect('250 g', 250);
        yield* weight.decoding().failEffect('250', 'Expected a weight in g or kg');
        yield* weight.verifyRoundTripEffect();
    }),
);
```

- `failEffect` compares the whole message, so it fits messages the schema states itself
- `verifyRoundTripEffect` draws values and passes a codec wrong in both directions, so literal pairs stand beside it
- `succeedEffect`, `failEffect`, and `verifyRoundTripEffect` keep services a schema needs in context
- `arbitrary().verifyGeneration()` proves a custom generator or shrinker draws values its schema accepts
