import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { Comparison } from '@rasm/pdf/comparison';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Stream, Struct } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (passages: (typeof Comparison.Change.cases.Inserted.Type)['after']) => passages.map(({ page, words: passageWords }) => [page, ...passageWords.map(({ text }) => text)]);

// --- [TESTS] ---------------------------------------------------------------------------

describe('document comparison', () => {
    it.effect.each([
        { name: 'an insertion', before: ['Alpha Gamma'], after: ['Alpha Beta Gamma'], expected: [['Inserted', [[0, 'Beta']]]] },
        {
            name: 'a deletion across pages',
            before: ['Alpha Beta', 'Gamma Delta'],
            after: ['Alpha', 'Delta'],
            expected: [
                [
                    'Deleted',
                    [
                        [0, 'Beta'],
                        [1, 'Gamma'],
                    ],
                ],
            ],
        },
        {
            name: 'a replacement on each page',
            before: ['Alpha Beta Gamma', 'Removed tail'],
            after: ['Alpha Delta Gamma', 'Added note'],
            expected: [
                ['Replaced', [[0, 'Beta']], [[0, 'Delta']]],
                ['Replaced', [[1, 'Removed', 'tail']], [[1, 'Added', 'note']]],
            ],
        },
    ])(
        'finds $name',
        Effect.fnUntraced(function* ({ before, after, expected }) {
            const [first, second] = yield* Effect.all([samplePdf(...before.map((line) => ({ lines: [line] }))), samplePdf(...after.map((line) => ({ lines: [line] })))]);
            const changes = yield* new Comparison({ before: first, after: second }).text();
            assert.deepStrictEqual(changes.map(Comparison.Change.match({ Inserted: (change) => [change._tag, words(change.after)], Deleted: (change) => [change._tag, words(change.before)], Replaced: (change) => [change._tag, words(change.before), words(change.after)] })), expected);
        }),
    );

    it.effect(
        'ignores case and accents independently before comparing words',
        Effect.fnUntraced(function* () {
            const [first, second] = yield* Effect.all([samplePdf({ lines: ['RESUME Caf\u{E9}'] }), samplePdf({ lines: ['Resume Cafe'] })]);
            const changes = yield* Effect.forEach([{}, { ignoreCase: true }, { ignoreDiacritics: true }, { ignoreCase: true, ignoreDiacritics: true }], (matching) =>
                new Comparison({ before: first, after: second }).text(matching).pipe(Effect.map((edits) => edits.filter(Comparison.Change.guards.Replaced).flatMap(({ after }) => words(after)))),
            );
            assert.deepStrictEqual(changes, [[[0, 'Resume', 'Cafe']], [[0, 'Cafe']], [[0, 'Resume']], []]);
        }),
    );

    it.effect(
        'bounds each separate pixel difference in points from the top left corner, outside the areas ignored',
        Effect.fnUntraced(function* () {
            const [blank, rectangles] = yield* Effect.all([
                samplePdf({ width: 200, height: 200 }),
                samplePdf({
                    width: 200,
                    height: 200,
                    draw: (page) => {
                        page.drawRectangle({ x: 20, y: 140, width: 30, height: 20, color: rgb(1, 0, 0) });
                        page.drawRectangle({ x: 130, y: 30, width: 40, height: 30, color: rgb(0, 0, 1) });
                    },
                }),
            ]);
            const compared = yield* Stream.runCollect(Stream.fromIterable([blank, rectangles]).pipe(Stream.flatMap((after) => new Comparison({ before: blank, after }).pixels({ resolution: 144, antialiasing: true }))));
            const partly = yield* Stream.runCollect(new Comparison({ before: blank, after: rectangles }).pixels({ resolution: 144, antialiasing: true, ignored: [Box.make({ x: 10, y: 30, width: 50, height: 40 }), Box.make({ x: 150, y: 140, width: 400, height: 30 })] }));
            assert.deepStrictEqual(partly.filter(Comparison.PageDifference.guards.Compared).map(Struct.pick(['mismatchedPixels', 'regions'])), [{ mismatchedPixels: 4 * 20 * 30, regions: [Box.make({ x: 130, y: 140, width: 20, height: 30 })] }]);
            assert.deepStrictEqual(compared.filter(Comparison.PageDifference.guards.Compared).map(Struct.pick(['mismatchedPixels', 'regions'])), [
                { mismatchedPixels: 0, regions: [] },
                { mismatchedPixels: 4 * (30 * 20 + 40 * 30), regions: [Box.make({ x: 20, y: 40, width: 30, height: 20 }), Box.make({ x: 130, y: 140, width: 40, height: 30 })] },
            ]);
        }),
    );

    it.effect(
        'reports both sizes of a resized page in place of its pixels',
        Effect.fnUntraced(function* () {
            const [before, after] = yield* Effect.all([samplePdf({ width: 200, height: 200 }), samplePdf({ width: 300, height: 200 })]);
            assert.deepStrictEqual(yield* Stream.runCollect(new Comparison({ before, after }).pixels({ resolution: 144 })), [
                Comparison.PageDifference.cases.Resized.make({ before: 0, after: 0, sizes: { before: Box.make({ x: 0, y: 0, width: 200, height: 200 }), after: Box.make({ x: 0, y: 0, width: 300, height: 200 }) } }),
            ]);
        }),
    );

    it.effect(
        'compares the pairs of pages given',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 100, height: 100 }, { width: 200, height: 100 });
            const differences = yield* Stream.runCollect(
                new Comparison({ before: document, after: document }).pixels({
                    resolution: 72,
                    pages: [
                        [0, 1],
                        [1, 1],
                    ],
                }),
            );
            assert.deepStrictEqual(
                differences.map(({ _tag, before, after }) => [_tag, before, after]),
                [
                    ['Resized', 0, 1],
                    ['Compared', 1, 1],
                ],
            );
        }),
    );

    it.effect(
        'patches only pages whose contents differ',
        Effect.fnUntraced(function* () {
            const [plain, stroked] = yield* Effect.all([samplePdf({}, {}), samplePdf({}, { draw: (page) => page.drawLine({ start: { x: 10, y: 10 }, end: { x: 100, y: 10 }, thickness: 0.2, color: rgb(0, 0, 0) }) })]);
            const { pageCounts, differences } = yield* new Comparison({ before: plain, after: stroked }).inventories;
            assert.deepStrictEqual([pageCounts, differences.map(({ page }) => page)], [{ before: 2, after: 2 }, [1]]);
        }),
    );
});
