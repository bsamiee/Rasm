import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, Data, Effect, Equivalence, Filter, Graph, type JsonPatch, Option, Schema, Stream, Struct, TextDiff } from 'effect';
import { PageInventory } from '#/content/page-inventory';
import { Raster } from '#/content/raster';
import { TextLayout } from '#/content/text-layout';
import type { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Located = { readonly page: number; readonly word: typeof TextLayout.Word.Type; readonly key: string };

const Passages = Schema.NonEmptyArray(Schema.Struct({ page: Schema.Natural, words: Schema.NonEmptyArray(TextLayout.Word) }));

const Change = Schema.TaggedUnion({ Inserted: { after: Passages }, Deleted: { before: Passages }, Replaced: { before: Passages, after: Passages } });

const Pages = { before: Schema.Natural, after: Schema.Natural };

const PageDifference = Schema.TaggedUnion({ Compared: { ...Pages, mismatchedPixels: Schema.Natural, difference: Raster, regions: Schema.Array(Box) }, Resized: { ...Pages, sizes: Schema.Struct({ before: Box, after: Box }) } });

const PixelOptions = Schema.Struct({
    ...Struct.omit(Raster.Options.fields, ['transparent']),
    threshold: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
    antialiasing: Schema.optionalKey(Schema.Boolean),
    ignored: Box.pipe(Schema.Array, Schema.optionalKey),
    pages: Schema.Tuple([Schema.Natural, Schema.Natural]).pipe(Schema.Array, Schema.optionalKey),
});

class Comparison extends Data.Class<{ readonly before: PdfDocument; readonly after: PdfDocument }> {
    static readonly Change = Change;
    static readonly PageDifference = PageDifference;
    static readonly PixelOptions = PixelOptions;

    text({ maxEdits, ...options }: typeof TextLayout.SearchOptions.Type & { readonly maxEdits?: number } = {}): Effect.Effect<readonly (typeof Change.Type)[], PdfError> {
        const fold = TextLayout.fold(options);
        const located = (document: PdfDocument): Effect.Effect<readonly Located[], PdfError> => Stream.runCollect(document.pages((page) => Effect.map(TextLayout.of(page, options), ({ words }) => words.map((word) => ({ page: page.index, word, key: fold(word.text) }))), options.pages)).pipe(Effect.map(Array.flatten));
        return Effect.map(Effect.all([located(this.before), located(this.after)]), ([before, after]) => {
            const edits = TextDiff.diffWith(Equivalence.mapInput(Equivalence.String, ({ key }: Located) => key))(before, after, { maxEdits });
            const runs = Array.isReadonlyArrayNonEmpty(edits) ? Array.groupWith(edits, (next, head) => next._tag !== 'Equal' && head._tag !== 'Equal') : [];
            return runs.flatMap((run) => {
                const deleted = groupByPage(Array.filterMap(run, Filter.tagged('Delete')).flatMap(Struct.get('items')));
                const inserted = groupByPage(Array.filterMap(run, Filter.tagged('Insert')).flatMap(Struct.get('items')));
                return Option.zipWith(deleted, inserted, (removed, added): typeof Change.Type => Change.cases.Replaced.make({ before: removed, after: added })).pipe(
                    Option.orElse(() => Option.map(deleted, (removed) => Change.cases.Deleted.make({ before: removed }))),
                    Option.orElse(() => Option.map(inserted, (added) => Change.cases.Inserted.make({ after: added }))),
                    Option.toArray,
                );
            });
        });
    }

    pixels(options: typeof PixelOptions.Type): Stream.Stream<typeof PageDifference.Type, PdfError> {
        return Stream.unwrap(
            Effect.gen({ self: this }, function* () {
                const { threshold, antialiasing, ignored = [], pages = Array.zip(this.before.indices, this.after.indices), ...raster } = yield* decodePixelOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'pixel comparison options')));
                const { default: pixelmatch } = yield* Effect.tryPromise({ try: () => import('pixelmatch'), catch: PdfError.from({ _tag: 'Unavailable' }, 'pixelmatch') });
                const points = Length.of(1 / raster.resolution, 'in').to('pt');
                const toPoints = ({ x, y }: Raster, { minX, minY, maxX, maxY }: Pick<Box, 'minX' | 'minY' | 'maxX' | 'maxY'>): Box => Box.fromBounds({ minX: (x + minX) * points, minY: (y + minY) * points, maxX: (x + maxX) * points, maxY: (y + maxY) * points });
                const sheet = (page: Raster): Box => toPoints(page, { minX: 0, minY: 0, maxX: page.width, maxY: page.height });
                const render = (document: PdfDocument, index: number) => Effect.scoped(Effect.flatMap(document.page(index), (page) => Raster.render(page, { ...raster, transparent: true })));
                return Stream.fromIterable(pages).pipe(
                    Stream.mapEffect(([before, after]) =>
                        Effect.flatMap(Effect.all([render(this.before, before), render(this.after, after)]), ([beforePage, afterPage]): Effect.Effect<typeof PageDifference.Type, PdfError> => {
                            const { width, height } = beforePage;
                            return width === afterPage.width && height === afterPage.height
                                ? Effect.try({
                                      try: () => {
                                          const data = new Uint8ClampedArray(beforePage.data.length);
                                          const mismatchedPixels = pixelmatch(beforePage.data, afterPage.data, data, width, height, { threshold, includeAA: antialiasing, diffMask: true, ignoreMask: createMask(beforePage, ignored, points) });
                                          return PageDifference.cases.Compared.make({ before, after, mismatchedPixels, difference: Raster.make({ ...beforePage, data }), regions: regions(data, width).map((region) => toPoints(beforePage, region)) });
                                      },
                                      catch: PdfError.from({ _tag: 'Failed', engine: 'pixelmatch' }, `pages ${before + 1} and ${after + 1}`),
                                  })
                                : Effect.succeed(PageDifference.cases.Resized.make({ before, after, sizes: { before: sheet(beforePage), after: sheet(afterPage) } }));
                        }),
                    ),
                );
            }),
        );
    }

    get inventories(): Effect.Effect<{ readonly pageCounts: { readonly before: number; readonly after: number }; readonly differences: readonly { readonly page: number; readonly patch: JsonPatch.JsonPatch }[] }, PdfError> {
        const inventories = (document: PdfDocument) => Stream.runCollect(document.pages(PageInventory.of));
        return Effect.map(Effect.all([inventories(this.before), inventories(this.after)]), ([before, after]) => ({
            pageCounts: { before: before.length, after: after.length },
            differences: Array.zipWith(before, after, inventoryDiffer.diff)
                .map((patch, page) => ({ page, patch }))
                .filter(({ patch }) => patch.length > 0),
        }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePixelOptions = Schema.decodeEffect(Schema.toType(PixelOptions));
const inventoryDiffer = Schema.toDifferJsonPatch(PageInventory);

const groupByPage = (located: readonly Located[]): Option.Option<typeof Passages.Type> =>
    Option.map(Option.liftPredicate(located, Array.isReadonlyArrayNonEmpty), (locatedWords) =>
        Array.map(
            Array.groupWith(locatedWords, (next, head) => next.page === head.page),
            (run) => ({ page: Array.headNonEmpty(run).page, words: Array.map(run, Struct.get('word')) }),
        ),
    );

const createMask = ({ x, y, width, height }: Raster, ignored: readonly Box[], points: number): Uint8Array => {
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
    const maskPixels = new Uint32Array(data.buffer);
    const firstPixel = maskPixels.findIndex((pixel) => pixel !== 0);
    const mark = maskPixels[firstPixel] ?? 0;
    const runs = Array.unfold(firstPixel, (position) => {
        const y = Math.floor(position / width);
        const limit = (y + 1) * width;
        const length = maskPixels.subarray(position, limit).indexOf(0);
        const end = length === -1 ? limit : position + length;
        return position === -1 ? Option.none() : Option.some([{ y, start: position - y * width, end: end - y * width }, maskPixels.indexOf(mark, end)] as const);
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
