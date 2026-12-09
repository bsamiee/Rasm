import type indesign from 'adobe:indesign';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type FindChangeKind<Key = keyof indesign.Application> = Key extends `findChange${infer Kind}Options` ? Kind : never;

// --- [MODELS] --------------------------------------------------------------------------

const FindChangeMode = Object.assign(Schema.Literals(['Text', 'Grep', 'Glyph', 'Object', 'Color', 'Transliterate'] satisfies readonly FindChangeKind[]), {
    members: <Kind extends FindChangeKind>(kind: Kind) => ({ find: `find${kind}` as const, change: `change${kind}` as const, preferences: { find: `find${kind}Preferences`, options: `findChange${kind}Options`, change: `change${kind}Preferences` } as const }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindChangeMode };
