import type indesign from 'adobe:indesign';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type FindChangeKind<Key = keyof indesign.Application> = Key extends `findChange${infer Kind}Options` ? Kind : never;

// --- [MODELS] --------------------------------------------------------------------------

const FindChangeMode = Object.assign(Schema.Literals(['Text', 'Grep', 'Glyph', 'Object', 'Color', 'Transliterate'] satisfies readonly FindChangeKind[]).annotate({ description: 'Find/change kind, each with its find and change methods and preference objects' }), {
    members: <Kind extends FindChangeKind>(kind: Kind) => ({ find: `find${kind}` as const, change: `change${kind}` as const, preferences: { find: `find${kind}Preferences`, options: `findChange${kind}Options`, change: `change${kind}Preferences` } as const }),
});
const Matches = Schema.Struct({
    count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }),
    matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindChangeMode, Matches };
