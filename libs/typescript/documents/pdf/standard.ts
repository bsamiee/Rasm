import { Equal, Option, Record, Schema, Struct } from 'effect';
import type { CheckOnlyLevel, Level } from 'kura-pdf-wasm';

// --- [TYPES] ---------------------------------------------------------------------------

type Facts = { readonly family: 'A' | 'X' | 'UA' | 'E' | 'VT'; readonly part: number; readonly conformance: Option.Option<string> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const facts = {
    '1a': { family: 'A', part: 1, conformance: Option.some('a') },
    '1b': { family: 'A', part: 1, conformance: Option.some('b') },
    '2a': { family: 'A', part: 2, conformance: Option.some('a') },
    '2b': { family: 'A', part: 2, conformance: Option.some('b') },
    '2u': { family: 'A', part: 2, conformance: Option.some('u') },
    '3a': { family: 'A', part: 3, conformance: Option.some('a') },
    '3b': { family: 'A', part: 3, conformance: Option.some('b') },
    '3u': { family: 'A', part: 3, conformance: Option.some('u') },
    '4': { family: 'A', part: 4, conformance: Option.none() },
    '4e': { family: 'A', part: 4, conformance: Option.some('e') },
    '4f': { family: 'A', part: 4, conformance: Option.some('f') },
    x1a: { family: 'X', part: 1, conformance: Option.some('a') },
    x3: { family: 'X', part: 3, conformance: Option.none() },
    x4: { family: 'X', part: 4, conformance: Option.none() },
    x4p: { family: 'X', part: 4, conformance: Option.some('p') },
    x5g: { family: 'X', part: 5, conformance: Option.some('g') },
    x5n: { family: 'X', part: 5, conformance: Option.some('n') },
    x5pg: { family: 'X', part: 5, conformance: Option.some('pg') },
    x6: { family: 'X', part: 6, conformance: Option.none() },
    x6n: { family: 'X', part: 6, conformance: Option.some('n') },
    x6p: { family: 'X', part: 6, conformance: Option.some('p') },
    e1: { family: 'E', part: 1, conformance: Option.none() },
    vt1: { family: 'VT', part: 1, conformance: Option.none() },
    vt2: { family: 'VT', part: 2, conformance: Option.none() },
    vt3: { family: 'VT', part: 3, conformance: Option.none() },
    ua1: { family: 'UA', part: 1, conformance: Option.none() },
    ua2: { family: 'UA', part: 2, conformance: Option.none() },
} as const satisfies Record<Exclude<Level, 'none'> | CheckOnlyLevel | 'ua1' | 'ua2', Facts>;

// --- [MODELS] --------------------------------------------------------------------------

const Standard = Object.assign(Schema.Literals(Struct.keys(facts)), {
    facts,
    designation: (standard: keyof typeof facts): string => {
        const { family, part, conformance } = facts[standard];
        return Option.match(conformance, { onNone: () => `PDF/${family}-${part}`, onSome: (letters) => `PDF/${family}-${part}${letters}` });
    },
    of: (claim: Facts): Option.Option<keyof typeof facts> => Record.findFirst(facts, (row: Facts) => row.family === claim.family && row.part === claim.part && Equal.equals(row.conformance, claim.conformance)).pipe(Option.map(([standard]) => standard)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Standard };
