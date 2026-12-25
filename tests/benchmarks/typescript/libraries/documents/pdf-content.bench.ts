import { Workload } from '@rasm/bench/workload';
import { Comparison } from '@rasm/pdf/comparison';
import { PageInventory } from '@rasm/pdf/content/page-inventory';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { PdfDocument } from '@rasm/pdf/document';
import { StructureElement } from '@rasm/pdf/interchange/structure-element';
import { Array, Effect, Match, Option, Stream, Struct } from 'effect';
import { PDFDocument, type PDFObject } from 'mupdf';
import { assert, describe, it } from 'vitest';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const TAGGED_PAGES = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

const tree = (node: PDFObject): unknown =>
    Match.value(node).pipe(
        Match.when(
            (held: PDFObject) => held.isArray(),
            (kids) => Array.makeBy(kids.length, (index) => tree(kids.get(index))),
        ),
        Match.when(
            (held: PDFObject) => held.isDictionary(),
            (element) => [element.get('S').asName(), tree(element.get('K'))],
        ),
        Match.orElse((content) => content.asNumber()),
    );

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('text, painted objects, and revisions of page content', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                [1, 10],
                Effect.fnUntraced(function* (pages: number) {
                    const { bytes, words } = yield* samplePdf(pages);
                    const [before, after] = yield* Effect.all([PdfDocument.open(bytes), Effect.flatMap(samplePdf(pages, 'brass'), (revised) => PdfDocument.open(revised.bytes))]);
                    return [pages, { document: before, comparison: new Comparison({ before, after }), words: words.map((page) => page.toSorted()) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('TextLayout.of pages', {
                        work: ({ document }) => document.pages((page) => Effect.map(TextLayout.of(page, { order: 'Geometric' }), ({ text }) => text)).pipe(Stream.runCollect, run),
                        verify: (texts, { words }) =>
                            assert.deepStrictEqual(
                                texts.map((text) => text.trim().split(/\s+/v).toSorted()),
                                words,
                            ),
                    }),
                    workload('PageInventory.of pages', {
                        work: ({ document }) => document.pages((page) => Effect.map(PageInventory.of(page), ({ strokes, hasTransparency }) => ({ widths: strokes.map(Struct.get('width')), transparent: hasTransparency }))).pipe(Stream.runCollect, run),
                        verify: (inventories, { words }) => {
                            assert.strictEqual(inventories.length, words.length);
                            assert.isTrue(inventories.every(({ widths, transparent }) => transparent && widths.length === 9 && [0.4, 0.75].every((drawn, index) => widths.filter((width) => Math.abs(width - drawn) < 1e-3).length === [8, 1][index])));
                        },
                    }),
                    workload('Comparison.text pages', {
                        work: ({ comparison }) => run(comparison.text()),
                        verify: (changes, { words }) =>
                            assert.deepStrictEqual(
                                changes.map((change) => (Comparison.Change.guards.Replaced(change) ? [change.before, change.after].map((passages) => passages.map(({ page, words: changed }) => [page, ...changed.map(Struct.get('text'))])) : change._tag)),
                                words.map((_, page) => [[[page, 'steel']], [[page, 'brass']]]),
                            ),
                    }),
                    workload('Comparison.pixels pages', {
                        work: ({ comparison }) => comparison.pixels({ resolution: 72 }).pipe(Stream.runCollect, run),
                        verify: (differences, { words }) => {
                            assert.strictEqual(differences.length, words.length);
                            assert.isTrue(differences.every((difference) => Comparison.PageDifference.guards.Compared(difference) && difference.regions.length > 0 && difference.regions.every(({ minX, maxX, minY, maxY }) => minX >= 56 && maxX <= 304 && minY >= 842 - 700 - 12 && maxY <= 842 - 700 + 6)));
                        },
                        digest: (differences) => differences.map((difference) => (Comparison.PageDifference.guards.Compared(difference) ? difference.mismatchedPixels : difference._tag)),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('structure tree of a tagged book', async ({ bench }) => {
        const { bytes } = await Effect.runPromise(samplePdf(TAGGED_PAGES));
        const inputs = [100, 2000].map((nodes) => {
            const paragraphs = nodes / TAGGED_PAGES;
            const sections = Array.makeBy(TAGGED_PAGES, (page) =>
                StructureElement.of(
                    'Sect',
                    Array.makeBy(paragraphs, (mcid) => StructureElement.of('P', [StructureElement.Content.make({ page, mcid, stream: Option.none() })])),
                ),
            );
            return [nodes, { paragraphs, root: StructureElement.of('Document', sections) }] as const;
        });
        await Workload.measure(bench, inputs, (workload) => [
            workload('StructureElement.write nodes', {
                work: ({ root }) =>
                    PdfDocument.open(bytes).pipe(
                        Effect.tap((document) => StructureElement.write(document, [root])),
                        Effect.flatMap((document) => document.bytes),
                        Effect.scoped,
                        Effect.runPromise,
                    ),
                verify: (output, { paragraphs }) => assert.deepStrictEqual(tree(new PDFDocument(output).getTrailer().get('Root', 'StructTreeRoot', 'K')), [['Document', Array.makeBy(TAGGED_PAGES, () => ['Sect', Array.makeBy(paragraphs, (mcid) => ['P', [mcid]])])]]),
                digest: (output) => tree(new PDFDocument(output).getTrailer().get('Root', 'StructTreeRoot', 'K')),
            }),
        ]);
    });
});
