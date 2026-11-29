import { Effect, Option, Record, Schema, Struct } from 'effect';
import { Kashida } from '#/script-families/perso-arabic/style';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = { latin: /[\p{L}&&\p{Script=Latin}]/v, 'perso-arabic': /[\p{L}&&\p{Script=Arabic}]/v } as const satisfies Record<string, RegExp>;
const LETTER = new RegExp(Object.values(LETTERS).map(Struct.get('source')).join('|'), 'v');

// --- [MODELS] --------------------------------------------------------------------------

const ScriptFamily = Object.assign(Schema.Literals(Struct.keys(LETTERS)).annotate({ description: 'Script family, latin holding English, perso-arabic holding Arabic, Persian, and the languages written in Arabic script' }), {
    of: (text: string): Option.Option<keyof typeof LETTERS> =>
        Option.flatMap(Option.fromNullishOr(LETTER.exec(text)?.[0]), (letter) =>
            Option.map(
                Record.findFirst(LETTERS, (script) => script.test(letter)),
                ([family]) => family,
            ),
        ),
    fields: { kashida: Kashida.pipe(Schema.withConstructorDefault(Effect.sync(() => Kashida.cases.None.make({})))) },
    partial: { kashida: Kashida },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptFamily };
