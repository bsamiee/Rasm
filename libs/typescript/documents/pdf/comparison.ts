import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, Data, Effect, Equivalence, Filter, Graph, type JsonPatch, Option, Schema, Stream, Struct, TextDiff } from 'effect';
import { PageInventory } from '#/content/page-inventory';
import { Raster } from '#/content/raster';
import { TextLayout } from '#/content/text-layout';
import type { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Located = { readonly page: number; readonly word: typeof TextLayout.Word.Type; readonly key: string };

const Passages = Schema.NonEmptyArray(Schema.Struct({ page: Schema.Natural, words: Schema.NonEmptyArray(TextLayout.Word) }));

const Change = Schema.TaggedUnion({ Inserted: { after: Passages }, Deleted: { before: Passages }, Replaced: { before: Passages, after: Passages } });

const Pages = { before: Schema.Natural, after: Schema.Natural };

const PageDifference = Schema.TaggedUnion({ Compared: { ...Pages, mismatched: Schema.Natural, difference: Raster, regions: Schema.Array(Box) }, Resized: { ...Pages, sizes: Schema.Struct({ before: Box, after: Box }) } });

const PixelOptions = Schema.Struct({
    ...Struct.omit(Raster.Options.fields, ['transparent']),
    threshold: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
    antialiasing: Schema.optionalKey(Schema.Boolean),
    ignored: Box.pipe(Schema.Array, Schema.optionalKey),
    pages: Schema.Tuple([Schema.Natural, Schema.Natural]).pipe(Schema.Array, Schema.optionalKey),
});

class Comparison extends Data.Class<{ readonly before: Document; readonly after: Document }> {
    static readonly Change = Change;
    static readonly PageDifference = PageDifference;
    static readonly PixelOptions = PixelOptions;

    text({ maxEdits, ...options }: typeof TextLayout.SearchOptions.Type & { readonly maxEdits?: number } = {}): Effect.Effect<readonly (typeof Change.Type)[], PdfError> {
        const fold = TextLayout.fold(options);
        const located = (document: Document): Effect.Effect<readonly Located[], PdfError> => Stream.runCollect(document.pages((page) => Effect.map(TextLayout.of(page, options), ({ words }) => words.map((word) => ({ page: page.index, word, key: fold(word.text) }))), options.pages)).pipe(Effect.map(Array.flatten));
        return Effect.map(Effect.all([located(this.before), located(this.after)]), ([before, after]) => {
            const edits = TextDiff.diffWith(Equivalence.mapInput(Equivalence.String, ({ key }: Located) => key))(before, after, { maxEdits });
            const runs = Array.isReadonlyArrayNonEmpty(edits) ? Array.groupWith(edits, (next, head) => next._tag !== 'Equal' && head._tag !== 'Equal') : [];
            return runs.flatMap((run) => {
                const deleted = passages(Array.filterMap(run, Filter.tagged('Delete')).flatMap(Struct.get('items')));
                const inserted = passages(Array.filterMap(run, Filter.tagged('Insert')).flatMap(Struct.get('items')));
                return [
                    ...deleted.pipe(
                        Option.zipWith(inserted, (removed, added) => Change.cases.Replaced.make({ before: removed, after: added })),
                        Option.toArray,
                    ),
                    ...(Option.isNone(inserted) ? Option.toArray(deleted).map((removed) => Change.cases.Deleted.make({ before: removed })) : []),
                    ...(Option.isNone(deleted) ? Option.toArray(inserted).map((added) => Change.cases.Inserted.make({ after: added })) : []),
                ];
            });
        });
    }

    pixels(options: typeof PixelOptions.Type): Stream.Stream<typeof PageDifference.Type, PdfError> {
        return Stream.unwrap(
            Effect.gen({ self: this }, function* () {
                const { threshold, antialiasing, ignored = [], pages = Array.zip(this.before.indices, this.after.indices), ...raster } = yield* decodePixelOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'pixel comparison options')));
                const { default: pixelmatch } = yield* Effect.tryPromise({ try: () => import('pixelmatch'), catch: PdfError.from({ _tag: 'Unavailable' }, 'pixelmatch') });
                const points = Length.to({ _tag: 'Absolute', value: 1 / raster.resolution, unit: 'in' }, 'pt');
                const placed = ({ x, y }: Raster, { minX, minY, maxX, maxY }: Pick<Box, 'minX' | 'minY' | 'maxX' | 'maxY'>): Box => Box.fromBounds({ minX: (x + minX) * points, minY: (y + minY) * points, maxX: (x + maxX) * points, maxY: (y + maxY) * points });
                const drawn = (document: Document, index: number) => Effect.scoped(Effect.flatMap(document.page(index), (page) => Raster.render(page, { ...raster, transparent: true })));
                return Stream.fromIterable(pages).pipe(
                    Stream.mapEffect(([before, after]) =>
                        Effect.flatMap(Effect.all([drawn(this.before, before), drawn(this.after, after)]), ([one, two]): Effect.Effect<typeof PageDifference.Type, PdfError> => {
                            const { width, height } = one;
                            return width === two.width && height === two.height
                                ? Effect.try({
                                      try: () => {
                                          const data = new Uint8ClampedArray(one.data.length);
                                          const mismatched = pixelmatch(one.data, two.data, data, width, height, { threshold, includeAA: antialiasing, diffMask: true, ignoreMask: masked(one, ignored, points) });
                                          return PageDifference.cases.Compared.make({ before, after, mismatched, difference: Raster.make({ ...one, data }), regions: regions(data, width).map((region) => placed(one, region)) });
                                      },
                                      catch: PdfError.from({ _tag: 'Engine', engine: 'pixelmatch' }, `pages ${before + 1} and ${after + 1}`),
                                  })
                                : Effect.succeed(PageDifference.cases.Resized.make({ before, after, sizes: { before: placed(one, { minX: 0, minY: 0, maxX: width, maxY: height }), after: placed(two, { minX: 0, minY: 0, maxX: two.width, maxY: two.height }) } }));
                        }),
                    ),
                );
            }),
        );
    }

    get structure(): Effect.Effect<{ readonly pages: { readonly before: number; readonly after: number }; readonly differences: readonly { readonly page: number; readonly patch: JsonPatch.JsonPatch }[] }, PdfError> {
        const inventories = (document: Document) => Stream.runCollect(document.pages(PageInventory.of));
        return Effect.map(Effect.all([inventories(this.before), inventories(this.after)]), ([before, after]) => ({
            pages: { before: before.length, after: after.length },
            differences: Array.zipWith(before, after, inventoryDiffer.diff)
                .map((patch, page) => ({ page, patch }))
                .filter(({ patch }) => patch.length > 0),
        }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePixelOptions = Schema.decodeEffect(Schema.toType(PixelOptions));
const inventoryDiffer = Schema.toDifferJsonPatch(PageInventory);

const passages = (located: readonly Located[]): Option.Option<typeof Passages.Type> =>
    Option.map(Option.liftPredicate(located, Array.isReadonlyArrayNonEmpty), (held) =>
        Array.map(
            Array.groupWith(held, (next, head) => next.page === head.page),
            (run) => ({ page: Array.headNonEmpty(run).page, words: Array.map(run, Struct.get('word')) }),
        ),
    );

const masked = ({ x, y, width, height }: Raster, ignored: readonly Box[], points: number): Uint8Array => {
    const mask = new Uint8Array(width * height);
    const sheet = Box.make({ x: 0, y: 0, width, height });
    ignored
        .flatMap(({ minX, minY, maxX, maxY }) => Option.toArray(sheet.intersect(Box.fromBounds({ minX: Math.floor(minX / points - x), minY: Math.floor(minY / points - y), maxX: Math.ceil(maxX / points - x), maxY: Math.ceil(maxY / points - y) }))))
        .filter(({ isEmpty }) => !isEmpty)
        .forEach(({ minX, minY, maxX, maxY }) =>
            Array.range(minY, maxY - 1).forEach((row) => {
                mask.fill(1, row * width + minX, row * width + maxX);
            }),
        );
    return mask;
};

const regions = (data: Uint8ClampedArray<ArrayBuffer>, width: number): readonly Box[] => {
    const drawn = new Uint32Array(data.buffer);
    const opening = drawn.findIndex((pixel) => pixel !== 0);
    const mark = drawn[opening] ?? 0;
    const runs = Array.unfold(opening, (at) => {
        const y = Math.floor(at / width);
        const stop = drawn.indexOf(0, at);
        const end = Math.min(stop === -1 ? drawn.length : stop, (y + 1) * width);
        return at === -1 ? Option.none() : Option.some([{ y, start: at - y * width, end: end - y * width }, drawn.indexOf(mark, end)] as const);
    });
    const rows = Map.groupBy(
        runs.map((run, index) => ({ ...run, index })),
        Struct.get('y'),
    );
    const edges = runs.flatMap((lower, target) => (rows.get(lower.y - 1) ?? []).filter((upper) => upper.start <= lower.end && lower.start <= upper.end).map(({ index }) => ({ source: index, target })));
    const graph = Graph.fromSnapshot({ type: 'undirected', nodes: runs.map((run, index) => ({ index, data: run })), edges: edges.map((edge, index) => ({ ...edge, index, data: undefined })) });
    return Graph.connectedComponents(graph).flatMap((members) => Option.toArray(Box.unionAll(members.map((index) => Array.getUnsafe(runs, index)).map(({ y, start, end }) => ({ minX: start, minY: y, maxX: end, maxY: y + 1 })))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
