import { assert, describe, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Effect, Option, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const ATLAS = Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: true, fields: [], methods: [] });
const ORDER = Declaration.cases.Enumeration.make({ name: 'Order', members: [{ name: 'ASC', description: Option.none(), value: Option.some(1) }] });

const failOnRead = (): never => {
    throw new Error('declaration read without a request for it');
};

// --- [TESTS] ---------------------------------------------------------------------------

describe(DeclarationCatalog, () => {
    it('indexes names in order without reading a declaration', () => {
        assert.deepStrictEqual(new DeclarationCatalog(() => ({ classes: { Chapter: failOnRead, Atlas: failOnRead }, enumerations: { Order: failOnRead } })).index, Declaration.cases.Index.make({ classes: ['Atlas', 'Chapter'], enumerations: ['Order'] }));
    });

    it.effect.each([
        { name: 'atlas', expected: ATLAS },
        { name: 'ORDER', expected: ORDER },
    ])(
        'finds $name in any letter case among declarations of both kinds',
        Effect.fnUntraced(function* ({ name, expected }) {
            assert.strictEqual(yield* DeclarationCatalog.of([ORDER, ATLAS]).declaration(name), expected);
        }),
    );

    it.effect.each([
        { name: 'Printer', enumerations: { Order: failOnRead }, reason: { _tag: 'Missing' }, candidates: ['Atlas', 'Order'] },
        { name: 'ATLAS', enumerations: { Atlas: failOnRead }, reason: { _tag: 'Ambiguous' }, candidates: ['Atlas', 'Atlas'] },
    ] as const)(
        'refuses $name as $reason._tag among $candidates without reading a declaration',
        Effect.fnUntraced(function* ({ name, enumerations, reason, candidates }) {
            const refused = yield* Effect.flip(new DeclarationCatalog(() => ({ classes: { Atlas: failOnRead }, enumerations })).declaration(name));
            assert.deepStrictEqual(Struct.pick(refused, ['_tag', 'reason', 'query', 'candidates']), { _tag: 'SearchError', reason, query: name, candidates });
        }),
    );
});
