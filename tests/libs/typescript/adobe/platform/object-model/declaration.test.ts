import { assert, describe, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { Effect, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ATLAS = Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: true, fields: [], methods: [] });
const ORDER = Declaration.cases.Enumeration.make({ name: 'Order', members: [{ name: 'ASC', description: Option.none(), value: Option.some(1) }] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const unread = (): never => {
    throw new Error('definition read without a request for it');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Declaration.TrimmedText', () => {
    it.each([
        { text: '\t\n ', expected: Option.none() },
        { text: ' Ink\n', expected: Option.some('Ink') },
    ])('decodes $text as $expected', ({ text, expected }) => {
        assert.deepStrictEqual(Schema.decodeSync(Declaration.TrimmedText)(text), expected);
    });
});

describe('Declaration.catalog', () => {
    it('indexes names in order without reading a definition', () => {
        assert.deepStrictEqual(Declaration.catalog({ Chapter: unread, Atlas: unread }, { Order: unread }).index, Declaration.cases.Index.make({ classes: ['Atlas', 'Chapter'], enumerations: ['Order'] }));
    });

    it.effect.each([
        { name: 'atlas', expected: ATLAS },
        { name: 'ORDER', expected: ORDER },
    ])(
        'finds $name in any letter case without reading another definition',
        Effect.fnUntraced(function* ({ name, expected }) {
            assert.strictEqual(yield* Declaration.catalog({ Atlas: () => ATLAS, Chapter: unread }, { Order: () => ORDER }).definition(name), expected);
        }),
    );

    it.effect.each([
        { name: 'Printer', enumerations: { Order: unread }, reason: { _tag: 'Missing' }, candidates: ['Atlas', 'Order'] },
        { name: 'ATLAS', enumerations: { Atlas: unread }, reason: { _tag: 'Ambiguous' }, candidates: ['Atlas', 'Atlas'] },
    ] as const)(
        'refuses $name as $reason._tag among $candidates without reading a definition',
        Effect.fnUntraced(function* ({ name, enumerations, reason, candidates }) {
            const refused = yield* Effect.flip(Declaration.catalog({ Atlas: unread }, enumerations).definition(name));
            assert.deepStrictEqual(Struct.pick(refused, ['_tag', 'reason', 'query', 'candidates']), { _tag: 'SearchError', reason, query: Option.some(name), candidates });
        }),
    );
});
