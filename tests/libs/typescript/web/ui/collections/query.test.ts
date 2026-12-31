import { assert, it } from '@effect/vitest';
import { RecordQuery } from '@rasm/records/query';
import { CollectionQuery } from '@rasm/web-ui/collections/query';
import { Array, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Order = Schema.Struct({ id: Schema.String, status: Schema.Literals(['paid', 'pending']), total: Schema.Finite, placed: Schema.optionalKey(Schema.DateTimeUtcFromString) });

// --- [FIXTURES] ------------------------------------------------------------------------

const { empty } = CollectionQuery;
const names = ['id', 'status', 'total'];

// --- [TESTS] ---------------------------------------------------------------------------

it('asks a server for the rows a person set, in the form its own query reads', () => {
    const query = empty.with({
        text: ' chair ',
        conditions: [
            { field: 'status', rule: ['paid'] },
            { field: 'total', rule: { gte: 5 } },
        ],
        group: { field: 'status' },
        sort: [{ field: 'total', descending: true }],
        page: { number: 3, size: 20 },
    });
    assert.deepStrictEqual(query.request, { text: 'chair', where: { status: ['paid'], total: { gte: 5 } }, order: ['status', { descending: 'total' }], limit: 20, offset: 40 });
    assert.deepStrictEqual(Schema.decodeUnknownSync(Schema.toCodecJson(RecordQuery(Order)))(query.request).where, { status: ['paid'], total: { gte: 5 } });
    assert.deepStrictEqual(empty.request, {});
});

it('keeps one condition per field where all have to hold, and leaves a paused one out', () => {
    const conditions = [
        { field: 'status', rule: ['paid'] },
        { field: 'total', rule: { gte: 5, not: [7] } },
        { field: 'status', rule: ['pending', 'paid'] },
        { field: 'total', rule: { lte: 9, not: [8] } },
        { field: 'total', rule: { gt: 100 }, paused: true },
    ] as const;
    assert.deepStrictEqual(empty.with({ conditions }).request, { where: { status: ['paid', 'pending'], total: { gte: 5, lte: 9, not: [7, 8] } } });
    assert.deepStrictEqual(empty.with({ match: 'any', conditions }).request.where, [{ status: ['paid'] }, { total: { gte: 5, not: [7] } }, { status: ['pending', 'paid'] }, { total: { lte: 9, not: [8] } }]);
    assert.deepStrictEqual(
        empty.with({
            conditions: [
                { field: 'total', rule: { gte: 5 } },
                { field: 'total', rule: [3] },
            ],
        }).request.where,
        { total: [3] },
    );
});

it('returns to the first page when other rows are found, and stays where only the look changes', () => {
    const paged = empty.with({ page: { number: 3, size: 20 } });
    assert.deepStrictEqual(
        [paged.with({ text: 'a' }), paged.toggleSort('total'), paged.with({ group: { field: 'status' } }), paged.toggleCollapsed('paid'), paged.withColumn(names, 'total', { width: 80 })].map(({ page }) => page?.number),
        [1, 1, 1, 3, 3],
    );
    assert.deepStrictEqual(
        [paged.withPageSize(50).page, paged.withPageSize(7).page, empty.withPageSize(10).page],
        [
            { number: 1, size: 50 },
            { number: 6, size: 7 },
            { number: 1, size: 10 },
        ],
    );
});

it('sorts by a press in both directions and then not at all, by several fields when asked', () => {
    const presses = Array.scan(['total', 'total', 'total', 'total'], empty, (query, field) => query.toggleSort(field, { descending: true }));
    assert.deepStrictEqual(
        presses.map(({ sort }) => sort.map(({ descending }) => descending)),
        [[], [true], [false], [], [true]],
    );
    assert.deepStrictEqual(empty.toggleSort('id').toggleSort('total', { isAdditional: true }).toggleSort('id', { isAdditional: true }).sort, [
        { field: 'id', descending: true },
        { field: 'total', descending: false },
    ]);
    assert.deepStrictEqual(empty.toggleSort('id').toggleSort('total').sort, [{ field: 'total', descending: false }]);
});

it('moves, sizes and pins columns, and puts one a release adds behind them', () => {
    const query = empty.withColumn(names, 'total', { before: 'id', pin: 'start' }).withColumn(names, 'status', { isVisible: false });
    assert.deepStrictEqual(
        query.resolveColumns([...names, 'placed']).map(({ id, isVisible, pin }) => [id, isVisible, pin]),
        [
            ['total', true, 'start'],
            ['id', true, null],
            ['status', false, null],
            ['placed', true, null],
        ],
    );
    assert.deepStrictEqual(
        query.withColumn(names, 'total', { before: null }).columns.map(({ id }) => id),
        ['id', 'status', 'total'],
    );
    assert.deepStrictEqual(
        query.resolveColumns(['id']).map(({ id }) => id),
        ['id'],
    );
});

it('drops from a saved query what the rows no longer have, and keeps its page', () => {
    const saved = empty.with({
        conditions: [
            { field: 'status', rule: ['refunded'] },
            { field: 'total', rule: { gte: 5 } },
            { field: 'gone', rule: [1] },
            { field: 'placed', rule: { gte: '2026-01-01T00:00:00.000Z' } },
        ],
        sort: [
            { field: 'gone', descending: true },
            { field: 'total', descending: false },
        ],
        group: { field: 'gone' },
        page: { number: 2, size: 10 },
    });
    const query = saved.reconcile(Order);
    assert.deepStrictEqual([query.conditions.map(({ field }) => field), query.sort.map(({ field }) => field), query.group, query.page?.number], [['total', 'placed'], ['total'], null, 2]);
});

it('folds a branch against the way all of them stand, and comes back from JSON the same', () => {
    const closed = empty.with({ collapsed: { all: true, except: empty.collapsed.except } }).toggleCollapsed('plans');
    assert.deepStrictEqual([empty.isCollapsed('plans'), empty.toggleCollapsed('plans').isCollapsed('plans'), closed.isCollapsed('plans'), closed.isCollapsed('notes'), closed.toggleCollapsed('plans', false).isCollapsed('plans')], [false, true, false, true, false]);
    const codec = Schema.toCodecJson(CollectionQuery);
    assert.deepStrictEqual(Schema.decodeSync(codec)(Schema.encodeSync(codec)(closed.toggleSort('total'))), closed.toggleSort('total'));
});
