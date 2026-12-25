import { assert, describe, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Effect, Option, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const ATLAS = Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: true, fields: [], methods: [] });
const ORDER = Declaration.cases.Enumeration.make({ name: 'Order', members: [{ name: 'ASC', description: Option.none(), value: Option.some(1) }] });

const unread = (): never => {
    throw new Error('definition read without a request for it');
};

// --- [TESTS] ---------------------------------------------------------------------------

describe(DeclarationCatalog, () => {
    it('indexes names in order without reading a definition', () => {
        assert.deepStrictEqual(new DeclarationCatalog({ classes: { Chapter: unread, Atlas: unread }, enumerations: { Order: unread } }).index, Declaration.cases.Index.make({ classes: ['Atlas', 'Chapter'], enumerations: ['Order'] }));
    });

    it.effect.each([
        { name: 'atlas', expected: ATLAS },
        { name: 'ORDER', expected: ORDER },
    ])(
        'finds $name in any letter case among definitions of both kinds',
        Effect.fnUntraced(function* ({ name, expected }) {
            assert.strictEqual(yield* DeclarationCatalog.of([ORDER, ATLAS]).definition(name), expected);
        }),
    );

    it.effect.each([
        { name: 'Printer', enumerations: { Order: unread }, reason: { _tag: 'Missing' }, candidates: ['Atlas', 'Order'] },
        { name: 'ATLAS', enumerations: { Atlas: unread }, reason: { _tag: 'Ambiguous' }, candidates: ['Atlas', 'Atlas'] },
    ] as const)(
        'refuses $name as $reason._tag among $candidates without reading a definition',
        Effect.fnUntraced(function* ({ name, enumerations, reason, candidates }) {
            const refused = yield* Effect.flip(new DeclarationCatalog({ classes: { Atlas: unread }, enumerations }).definition(name));
            assert.deepStrictEqual(Struct.pick(refused, ['_tag', 'reason', 'query', 'candidates']), { _tag: 'SearchError', reason, query: Option.some(name), candidates });
        }),
    );
});
