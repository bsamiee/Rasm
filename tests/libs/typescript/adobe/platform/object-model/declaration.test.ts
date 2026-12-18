import { assert, describe, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { Effect, Option, Schema } from 'effect';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('declaration catalog', () => {
    it('decodes whitespace alone as no text', () => {
        assert.deepStrictEqual(Schema.decodeSync(Declaration.TrimmedText)('\t\n '), Option.none());
    });

    it.effect(
        'catalog sorts an index without realizing definitions and realizes only the requested class or enumeration',
        Effect.fnUntraced(function* () {
            const atlas = Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: true, fields: [], methods: [] });
            const chapter = Declaration.cases.Class.make({ name: 'Chapter', parents: [], constructible: false, fields: [], methods: [] });
            const order = Declaration.cases.Enumeration.make({ name: 'Order', members: [{ name: 'ASC', description: Option.none(), value: Option.some(1) }] });
            const loadAtlas = vi.fn<() => typeof atlas>(() => atlas);
            const loadChapter = vi.fn<() => typeof chapter>(() => chapter);
            const loadOrder = vi.fn<() => typeof order>(() => order);
            const { index, definition } = Declaration.catalog({ Chapter: loadChapter, Atlas: loadAtlas }, { Order: loadOrder });
            assert.deepStrictEqual({ classes: index.classes, enumerations: index.enumerations }, { classes: ['Atlas', 'Chapter'], enumerations: ['Order'] });
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [0, 0, 0]);
            assert.strictEqual(yield* definition('atlas'), atlas);
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [1, 0, 0]);
            assert.strictEqual(yield* definition('ORDER'), order);
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [1, 0, 1]);
        }),
    );

    it.effect.each([
        { query: 'Printer', enumeration: 'Order', reason: 'Missing', candidates: ['Atlas', 'Order'] },
        { query: 'ATLAS', enumeration: 'Atlas', reason: 'Ambiguous', candidates: ['Atlas', 'Atlas'] },
    ])(
        'catalog refuses $query as $reason without evaluating candidate definitions',
        Effect.fnUntraced(function* ({ query, enumeration, reason, candidates }) {
            const atlas = vi.fn<() => typeof Declaration.cases.Class.Type>(() => Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: false, fields: [], methods: [] }));
            const order = vi.fn<() => typeof Declaration.cases.Enumeration.Type>(() => Declaration.cases.Enumeration.make({ name: enumeration, members: [] }));
            const failure = yield* Effect.flip(Declaration.catalog({ Atlas: atlas }, { [enumeration]: order }).definition(query));
            assert.deepStrictEqual({ tag: failure._tag, reason: failure.reason._tag, subject: failure.subject, query: failure.query, candidates: failure.candidates }, { tag: 'SearchError', reason, subject: 'class or enumeration', query: Option.some(query), candidates });
            assert.deepStrictEqual([atlas.mock.calls.length, order.mock.calls.length], [0, 0]);
        }),
    );
});
