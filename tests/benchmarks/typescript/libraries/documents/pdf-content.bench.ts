import { Workload } from '@rasm/bench/workload';
import { Comparison } from '@rasm/pdf/comparison';
import { Inspection } from '@rasm/pdf/content/inspection';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Structure, StructureElement } from '@rasm/pdf/interchange/structure';
import { Array, Effect, Iterable, Match, Option, Stream, Struct } from 'effect';
import type { PDFObject } from 'mupdf';
import { assert, describe, it } from 'vitest';
import { specSheets } from '#/spec-sheets';

// --- [VALUES] --------------------------------------------------------------------------

const TAGGED_PAGES = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

const stated = Structure.Node.match({ Element: ({ name, kids }): readonly (string | number)[] => [name, ...kids.flatMap(stated)], Content: ({ mcid }) => [mcid], Object: ({ object }) => [object] });

const tagged = (node: PDFObject): readonly (string | number)[] => {
    const marked = node.isDictionary() ? node.get('MCID') : node;
    const kids = node.isArray()
        ? Array.fromIterable(
              Iterable.take(
                  Iterable.makeBy((index) => node.get(index)),
                  node.length,
              ),
          ).flatMap(tagged)
        : [];
    return Match.value({ leaf: marked.isInteger(), element: node.isDictionary() }).pipe(
        Match.when({ leaf: true }, () => [marked.asNumber()]),
        Match.when({ element: true }, () => [node.get('S').asName(), ...tagged(node.get('K'))]),
        Match.orElse(() => kids),
    );
};

// --- [FIXTURES] ------------------------------------------------------------------------

const element = (name: string, kids: readonly (typeof Structure.Node.Type)[]) => StructureElement.make({ role: Option.none(), name, namespace: Option.none(), ...Struct.Record(['title', 'alt', 'actualText', 'expansion', 'language', 'id'], Option.none<string>()), attributes: [], kids });

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('text, painted objects, and revisions of page content', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                [1, 10],
                Effect.fnUntraced(function* (pages: number) {
                    const { bytes, words } = yield* specSheets(pages);
                    const revised = yield* specSheets(pages, 'brass');
                    return [pages, { document: yield* Document.open(bytes), revised: yield* Document.open(revised.bytes), words: words.map((page) => page.toSorted()) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Text.pages pages', {
                        work: ({ document }) =>
                            run(
                                Text.pages(document, { order: 'Geometric' }).pipe(
                                    Stream.map(({ layout }) => layout.text()),
                                    Stream.runCollect,
                                ),
                            ),
                        verify: (texts, { words }) =>
                            assert.deepStrictEqual(
                                texts.map((text) => text.trim().split(/\s+/v).toSorted()),
                                words,
                            ),
                    }),
                    workload('Inspection.inventory pages', {
                        work: ({ document }) => run(Effect.forEach(Document.indices(document), (index) => Inspection.inventory(document, index)).pipe(Effect.map((inventories) => inventories.map((inventory) => ({ widths: inventory.strokes.map(Struct.get('width')), transparent: inventory.transparent() }))))),
                        verify: (inventories, { words }) => {
                            assert.strictEqual(inventories.length, words.length);
                            assert.isTrue(inventories.every(({ widths, transparent }) => transparent && widths.length === 9 && [0.4, 0.75].every((drawn, index) => widths.filter((width) => Math.abs(width - drawn) < 1e-3).length === [8, 1][index])));
                        },
                    }),
                    workload('Comparison.text pages', {
                        work: ({ document, revised }) => run(Comparison.text(document, revised)),
                        verify: (changes, { words }) =>
                            assert.deepStrictEqual(
                                changes.map((change) => (Comparison.Change.guards.Replaced(change) ? [change.before, change.after].map((passages) => passages.map(({ page, words: changed }) => [page, ...changed.map(Struct.get('text'))])) : change._tag)),
                                words.map((_, page) => [[[page, 'steel']], [[page, 'brass']]]),
                            ),
                    }),
                    workload('Comparison.pixels pages', {
                        work: ({ document, revised }) => run(Comparison.pixels(document, revised, Comparison.PixelOptions.make({ resolution: 72 })).pipe(Stream.runCollect)),
                        verify: (differences, { words }) => {
                            assert.strictEqual(differences.length, words.length);
                            assert.isTrue(differences.every((difference) => Comparison.PageDifference.guards.Compared(difference) && difference.regions.length > 0 && difference.regions.every(({ minX, maxX, minY, maxY }) => minX >= 56 && maxX <= 304 && minY >= 842 - 700 - 12 && maxY <= 842 - 700 + 6)));
                        },
                        digest: (differences) => differences.map((difference) => (Comparison.PageDifference.guards.Compared(difference) ? difference.mismatched : difference._tag)),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('tagged structure tree', async ({ bench }) => {
        const engine = await Effect.runPromise(Document.mupdf);
        const { bytes } = await Effect.runPromise(specSheets(TAGGED_PAGES));
        const outline = (written: Uint8Array) => tagged(new engine.PDFDocument(written).getTrailer().get('Root', 'StructTreeRoot', 'K'));
        await Workload.measure(
            bench,
            [100, 2000].map(
                (nodes) =>
                    [
                        nodes,
                        [
                            element(
                                'Document',
                                Array.makeBy(TAGGED_PAGES, (page) =>
                                    element(
                                        'Sect',
                                        Array.makeBy(nodes / TAGGED_PAGES, (mcid) => element('P', [Structure.Node.cases.Content.make({ page, mcid, stream: Option.none() })])),
                                    ),
                                ),
                            ),
                        ],
                    ] as const,
            ),
            (workload) => [
                workload('Structure.write nodes', {
                    work: (forest) =>
                        Effect.runPromise(
                            Document.open(bytes).pipe(
                                Effect.tap((document) => Structure.write(document, forest)),
                                Effect.flatMap(Document.save),
                                Effect.scoped,
                            ),
                        ),
                    verify: (written, forest) => assert.deepStrictEqual(outline(written), forest.flatMap(stated)),
                    digest: outline,
                }),
            ],
        );
    });
});
