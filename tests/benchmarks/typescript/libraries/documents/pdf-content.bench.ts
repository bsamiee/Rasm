import { Inspection } from '@rasm/pdf/content/inspection';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Structure } from '@rasm/pdf/interchange/structure';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Number, Option, Predicate, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { SpecSheets } from '#/spec-sheets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAGGED_PAGES = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

const element = (name: string, kids: readonly (typeof Structure.Node.Type)[]) => Structure.Element.make({ role: Option.none(), name, namespace: Option.none(), ...Struct.Record(['title', 'alt', 'actualText', 'expansion', 'language', 'id'], Option.none<string>()), attributes: [], kids });

const outline = (forest: readonly (typeof Structure.Node.Type)[]): readonly (string | number)[] =>
    forest.flatMap(
        Structure.Node.match({
            Element: ({ name, kids }) => [name, ...outline(kids)],
            Content: ({ page, mcid }) => [page, mcid],
            Object: ({ page, object }) => [page, object],
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('geometric text and painted-object inventory over content streams', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const rows = yield* Effect.forEach(Array.make(1, 50), (pages) =>
                Effect.map(SpecSheets.build(pages, random), ({ bytes, text }) => [
                    BenchmarkCase.async(bench, `text.extract+inspection.inventory ${pages} pages`, {
                        work: () =>
                            Document.open(bytes).pipe(
                                Effect.flatMap((document) =>
                                    Effect.forEach(Document.indices(document), (index) =>
                                        Effect.all([Text.extract({ document, index }, { order: 'Geometric' }), Inspection.inventory(document, index)]).pipe(
                                            Effect.map(([layout, inventory]) => ({
                                                text: layout.text(),
                                                bounds: layout.blocks.filter(Text.Layout.Block.guards.Text).flatMap(({ lines }) => lines.map(({ bounds }) => bounds.width * bounds.height)),
                                                strokes: inventory.strokes.length,
                                                transparent: inventory.transparent(),
                                                painted: Option.isSome(inventory.painted),
                                            })),
                                        ),
                                    ),
                                ),
                                Effect.scoped,
                                run,
                            ),
                        validate: (inspected) => {
                            assert.isTrue(inspected.every(({ bounds }) => bounds.length >= 8 && bounds.every((area) => area > 0 && globalThis.Number.isFinite(area))));
                            assert.isTrue(inspected.every(({ strokes, painted, transparent }) => strokes >= 9 && painted && transparent));
                            assert.deepStrictEqual(
                                inspected.map((page) => SpecSheets.digest([page.text])),
                                text.map((page) => SpecSheets.digest([page])),
                            );
                        },
                        fingerprint: (inspected) => inspected.map((page) => [page.text, Number.sumAll(page.bounds), page.strokes, page.painted, page.transparent]),
                    }),
                ]),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.runPromise));

    it('tagged structure tree write with marked-content references and read back', async ({ bench, random }) => {
        const { bytes } = await Effect.runPromise(SpecSheets.build(TAGGED_PAGES, random));
        const rows = Array.map(Array.make(100, 10_000), (nodes) => {
            const tree = element(
                'Document',
                Array.makeBy(TAGGED_PAGES, (page) =>
                    element(
                        'Sect',
                        Array.makeBy(nodes / TAGGED_PAGES, (mcid) => element('P', [Structure.Node.cases.Content.make({ page, mcid, stream: Option.none() })])),
                    ),
                ),
            );
            return [
                BenchmarkCase.async(bench, `structure.write+read ${nodes} nodes`, {
                    work: () =>
                        Effect.runPromise(
                            Document.open(bytes).pipe(
                                Effect.flatMap((document) => Structure.write(document, [tree]).pipe(Effect.andThen(Structure.read(document)))),
                                Effect.flatMap(Effect.fromOption),
                                Effect.scoped,
                            ),
                        ),
                    validate: (roots) => {
                        const read = outline(roots);
                        assert.strictEqual(read.filter(Predicate.isString).length, 1 + TAGGED_PAGES + nodes);
                        assert.strictEqual(read.filter(Predicate.isNumber).length, 2 * nodes);
                    },
                    fingerprint: outline,
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
