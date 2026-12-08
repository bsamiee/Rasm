import { Option, Record, Schema, Struct, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ScriptFamily = keyof typeof LETTERS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = { latin: /[\p{L}&&\p{Script=Latin}]/v, 'perso-arabic': /[\p{L}&&\p{Script=Arabic}]/v } as const satisfies Record<string, RegExp>;
const LETTER = new RegExp(Record.values(LETTERS).map(Struct.get('source')).join('|'), 'v');

// --- [MODELS] --------------------------------------------------------------------------

const ScriptFamily = Object.assign(Schema.Literals(Struct.keys(LETTERS)), {
    of: (text: string): Option.Option<ScriptFamily> =>
        Option.fromNullishOr(LETTER.exec(text)?.[0]).pipe(
            Option.flatMap((letter) => Record.findFirst(LETTERS, (script) => script.test(letter))),
            Option.map(Tuple.get(0)),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptFamily };
