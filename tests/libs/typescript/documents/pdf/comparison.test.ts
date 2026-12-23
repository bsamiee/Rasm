import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { Comparison } from '@rasm/pdf/comparison';
import { Document } from '@rasm/pdf/document';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Stream, Struct, flow } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (passages: (typeof Comparison.Change.cases.Inserted.Type)['after']) => passages.map(({ page, words: held }) => [page, ...held.map(({ text }) => text)]);

// --- [FIXTURES] ------------------------------------------------------------------------

const opened = flow(
    samplePdf,
    Effect.flatMap((bytes) => Document.open(bytes)),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('document comparison', () => {
    it.effect.each([
        { name: 'no change in equal text', before: ['Alpha Beta'], after: ['Alpha Beta'], expected: [] },
        { name: 'an insertion', before: ['Alpha Gamma'], after: ['Alpha Beta Gamma'], expected: [['Inserted', [[0, 'Beta']]]] },
        { name: 'a deletion', before: ['Alpha Beta Gamma'], after: ['Alpha Gamma'], expected: [['Deleted', [[0, 'Beta']]]] },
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
            const [first, second] = yield* Effect.all([opened(...before.map((line) => ({ lines: [line] }))), opened(...after.map((line) => ({ lines: [line] })))]);
            const changes = yield* Comparison.text(first, second);
            assert.deepStrictEqual(changes.map(Comparison.Change.match({ Inserted: (change) => [change._tag, words(change.after)], Deleted: (change) => [change._tag, words(change.before)], Replaced: (change) => [change._tag, words(change.before), words(change.after)] })), expected);
        }),
    );

    it.effect(
        'ignores case and accents independently before comparing words',
        Effect.fnUntraced(function* () {
            const [first, second] = yield* Effect.all([opened({ lines: ['RESUME Caf\u{E9}'] }), opened({ lines: ['Resume Cafe'] })]);
            const changes = yield* Effect.forEach([{}, { ignoreCase: true }, { ignoreDiacritics: true }, { ignoreCase: true, ignoreDiacritics: true }], (matching) =>
                Comparison.text(first, second, matching).pipe(Effect.map((edits) => edits.filter(Comparison.Change.guards.Replaced).flatMap(({ after }) => words(after)))),
            );
            assert.deepStrictEqual(changes, [[[0, 'Resume', 'Cafe']], [[0, 'Cafe']], [[0, 'Resume']], []]);
        }),
    );

    it.effect(
        'bounds each separate pixel difference in points from the top left corner',
        Effect.fnUntraced(function* () {
            const [blank, marked] = yield* Effect.all([
                opened({ width: 200, height: 200 }),
                opened({
                    width: 200,
                    height: 200,
                    draw: (page) => {
                        page.drawRectangle({ x: 20, y: 140, width: 30, height: 20, color: rgb(1, 0, 0) });
                        page.drawRectangle({ x: 130, y: 30, width: 40, height: 30, color: rgb(0, 0, 1) });
                    },
                }),
            ]);
            const compared = yield* Stream.runCollect(Stream.fromIterable([blank, marked]).pipe(Stream.flatMap((after) => Comparison.pixels(blank, after, { resolution: 144, antialiasing: true }))));
            assert.deepStrictEqual(compared.filter(Comparison.PageDifference.guards.Compared).map(Struct.pick(['mismatched', 'regions'])), [
                { mismatched: 0, regions: [] },
                { mismatched: 4 * (30 * 20 + 40 * 30), regions: [Box.make({ x: 20, y: 40, width: 30, height: 20 }), Box.make({ x: 130, y: 140, width: 40, height: 30 })] },
            ]);
        }),
    );

    it.effect(
        'reports both sizes of a resized page in place of its pixels',
        Effect.fnUntraced(function* () {
            const [before, after] = yield* Effect.all([opened({ width: 200, height: 200 }), opened({ width: 300, height: 200 })]);
            assert.deepStrictEqual(yield* Stream.runCollect(Comparison.pixels(before, after, { resolution: 144 })), [Comparison.PageDifference.cases.Resized.make({ before: 0, after: 0, sizes: { before: Box.make({ x: 0, y: 0, width: 200, height: 200 }), after: Box.make({ x: 0, y: 0, width: 300, height: 200 }) } })]);
        }),
    );

    it.effect(
        'compares the pairs of pages given',
        Effect.fnUntraced(function* () {
            const document = yield* opened({ width: 100, height: 100 }, { width: 200, height: 100 });
            const differences = yield* Stream.runCollect(
                Comparison.pixels(document, document, {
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

    it.effect.each([
        { name: 'a resolution of zero', options: { resolution: 0 }, expected: 'SchemaError' },
        { name: 'a threshold above one', options: { resolution: 72, threshold: 1.5 }, expected: 'SchemaError' },
        { name: 'a page outside the document', options: { resolution: 72, pages: [[0, 1]] as const }, expected: 'NoSuchElementError' },
    ])(
        'refuses $name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const document = yield* opened({});
            const { _tag } = yield* Stream.runDrain(Comparison.pixels(document, document, options)).pipe(Effect.flip);
            assert.strictEqual(_tag, expected);
        }),
    );

    it.effect(
        'patches only pages whose contents differ',
        Effect.fnUntraced(function* () {
            const [plain, stroked] = yield* Effect.all([opened({}, {}), opened({}, { draw: (page) => page.drawLine({ start: { x: 10, y: 10 }, end: { x: 100, y: 10 }, thickness: 0.2, color: rgb(0, 0, 0) }) })]);
            const { pages, differences } = yield* Comparison.structure(plain, stroked);
            assert.deepStrictEqual([pages, differences.map(({ page }) => page)], [{ before: 2, after: 2 }, [1]]);
        }),
    );
});
