import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, type Cause, Effect, Equivalence, Filter, Graph, type JsonPatch, Option, Predicate, Schema, type Scope, Stream, Struct, TextDiff } from 'effect';
import type { PDFDocument } from 'mupdf';
import { Inspection } from '#/content/inspection';
import { Raster } from '#/content/raster';
import { Text } from '#/content/text';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Placed = { readonly page: number; readonly word: typeof Text.Word.Type; readonly key: string };

type Sample = { readonly bitmap: typeof Raster.Bitmap.Type; readonly x: number; readonly y: number };

// --- [MODELS] --------------------------------------------------------------------------

class Passage extends Schema.Opaque<Passage>()(Schema.Struct({ page: Schema.Natural, words: Schema.NonEmptyArray(Text.Word) })) {}

const Passages = Schema.NonEmptyArray(Passage);

const Change = Schema.TaggedUnion({
    Inserted: { after: Passages },
    Deleted: { before: Passages },
    Replaced: { before: Passages, after: Passages },
});

const PageDifference = Schema.TaggedUnion({
    Compared: { before: Schema.Natural, after: Schema.Natural, mismatched: Schema.Natural, difference: Raster.Bitmap, regions: Schema.Array(Box) },
    Resized: { before: Schema.Natural, after: Schema.Natural, sizes: Schema.Struct({ before: Box, after: Box }) },
});

class PixelOptions extends Schema.Opaque<PixelOptions>()(
    Schema.Struct({
        resolution: Raster.Options.fields.resolution,
        threshold: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
        antialiasing: Schema.optionalKey(Schema.Boolean),
        pages: Schema.Tuple([Schema.Natural, Schema.Natural]).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePixelOptions = Schema.decodeEffect(PixelOptions);
const inventoryDiffer = Schema.toDifferJsonPatch(Inspection.Inventory);

const placed = (document: PDFDocument, options: typeof Text.Options.Type, fold: (text: string) => string): Effect.Effect<readonly Placed[], PdfError> =>
    Stream.runCollect(Text.pages(document, options)).pipe(
        Effect.map((pages) => pages.flatMap(({ page, layout }) => layout.words().map((word) => ({ page, word, key: fold(word.text) })))),
        Effect.catchTag('NoSuchElementError', Effect.die),
    );

const passages = (items: readonly Placed[]): Option.Option<Array.NonEmptyReadonlyArray<Passage>> =>
    Option.liftPredicate(items, Array.isReadonlyArrayNonEmpty).pipe(
        Option.map((held) =>
            Array.map(
                Array.groupWith(held, (next, head) => next.page === head.page),
                (run) => Passage.make({ page: Array.headNonEmpty(run).page, words: Array.map(run, Struct.get('word')) }),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Comparison = {
    Passage,
    Change,
    PageDifference,
    PixelOptions,
    text: Effect.fn('Comparison.text')(function* (before: PDFDocument, after: PDFDocument, { maxEdits, ...options }: typeof Text.Options.Type & typeof Text.Matching.Type & { readonly maxEdits?: number } = {}) {
        const fold = Text.Matching.fold(Struct.pick(options, Struct.keys(Text.Matching.fields)));
        const extraction = Struct.omit(options, Struct.keys(Text.Matching.fields));
        const [first, second] = yield* Effect.all([placed(before, extraction, fold), placed(after, extraction, fold)]);
        const edits = TextDiff.diffWith(Equivalence.mapInput(Equivalence.String, (item: Placed) => item.key))(first, second, { maxEdits });
        return Array.isReadonlyArrayNonEmpty(edits)
            ? Array.groupWith(edits, (next, head) => !Predicate.isTagged(next, 'Equal') && !Predicate.isTagged(head, 'Equal')).flatMap((group) => {
                  const deleted = passages(Array.filterMap(group, Filter.tagged('Delete')).flatMap(Struct.get('items')));
                  const inserted = passages(Array.filterMap(group, Filter.tagged('Insert')).flatMap(Struct.get('items')));
                  return Option.toArray(
                      Option.firstSomeOf([Option.map(Option.all({ before: deleted, after: inserted }), (pair) => Change.cases.Replaced.make(pair)), Option.map(deleted, (held) => Change.cases.Deleted.make({ before: held })), Option.map(inserted, (held) => Change.cases.Inserted.make({ after: held }))]),
                  );
              })
            : [];
    }),
    pixels: (before: PDFDocument, after: PDFDocument, options: PixelOptions): Stream.Stream<typeof PageDifference.Type, PdfError | Cause.NoSuchElementError | Schema.SchemaError> =>
        Effect.gen(function* () {
            const { resolution, threshold, antialiasing, pages = Array.zip(Document.indices(before), Document.indices(after)) } = yield* decodePixelOptions(options);
            const { default: pixelmatch } = yield* Effect.tryPromise({ try: () => import('pixelmatch'), catch: PdfError.from({ _tag: 'Unavailable' }, 'pixelmatch') });
            const points = Length.to({ _tag: 'Absolute', value: 1 / resolution, unit: 'in' }, 'pt');
            const sample = (document: PDFDocument, index: number): Effect.Effect<Sample, PdfError | Cause.NoSuchElementError | Schema.SchemaError, Scope.Scope> =>
                Raster.render({ document, index }, { resolution, colorSpace: 'RGB', alpha: true }).pipe(Effect.flatMap((pixmap) => Effect.map(Raster.bitmap(pixmap), (bitmap) => ({ bitmap, x: pixmap.getX(), y: pixmap.getY() }))));
            const place =
                ({ x, y }: Sample) =>
                (extent: Box): Box =>
                    Box.fromBounds({ minX: (x + extent.minX) * points, minY: (y + extent.minY) * points, maxX: (x + extent.maxX) * points, maxY: (y + extent.maxY) * points });
            const frame = (held: Sample): Box => place(held)(Box.make({ x: 0, y: 0, width: held.bitmap.width, height: held.bitmap.height }));
            return Stream.fromIterable(pages).pipe(
                Stream.mapEffect(
                    Effect.fnUntraced(function* ([first, second]: readonly [number, number]) {
                        const [one, two] = yield* Effect.all([sample(before, first), sample(after, second)]);
                        const { width, height } = one.bitmap;
                        return yield* one.bitmap.width !== two.bitmap.width || one.bitmap.height !== two.bitmap.height
                            ? Effect.succeed(PageDifference.cases.Resized.make({ before: first, after: second, sizes: { before: frame(one), after: frame(two) } }))
                            : Effect.try({
                                  try: () => {
                                      const output = new Uint8ClampedArray(one.bitmap.data.length);
                                      const mismatched = pixelmatch(one.bitmap.data, two.bitmap.data, output, width, height, { threshold, includeAA: antialiasing, diffMask: true });
                                      const drawn = Uint8Array.from(new Uint32Array(output.buffer, output.byteOffset, width * height), (pixel) => (pixel === 0 ? 0 : 1));
                                      const runs = Array.unfold(drawn.indexOf(1), (from) =>
                                          Option.map(
                                              Option.liftPredicate(from, (at) => at !== -1),
                                              (at) => {
                                                  const y = Math.floor(at / width);
                                                  const stop = drawn.indexOf(0, at);
                                                  const end = Math.min(stop === -1 ? drawn.length : stop, (y + 1) * width);
                                                  return [{ y, start: at - y * width, end: end - y * width }, drawn.indexOf(1, end)] as const;
                                              },
                                          ),
                                      ).map((run, index) => ({ ...run, index }));
                                      const rows = Map.groupBy(runs, Struct.get('y'));
                                      const components = Graph.connectedComponents(
                                          Graph.fromSnapshot({
                                              type: 'undirected',
                                              nodes: runs.map(({ index }) => ({ index, data: undefined })),
                                              edges: runs.flatMap((lower) => (rows.get(lower.y - 1) ?? []).filter((upper) => upper.start <= lower.end && lower.start <= upper.end).map((upper) => [upper.index, lower.index] as const)).map(([source, target], index) => ({ index, source, target, data: undefined })),
                                          }),
                                      );
                                      return PageDifference.cases.Compared.make({
                                          before: first,
                                          after: second,
                                          mismatched,
                                          difference: Raster.Bitmap.make({ ...one.bitmap, data: output }),
                                          regions: components.flatMap((members) => Box.unionAll(members.map((index) => Array.getUnsafe(runs, index)).map(({ y, start, end }) => ({ minX: start, minY: y, maxX: end, maxY: y + 1 }))).pipe(Option.map(place(one)), Option.toArray)),
                                      });
                                  },
                                  catch: PdfError.from({ _tag: 'Engine', engine: 'pixelmatch' }, `pages ${first + 1} and ${second + 1}`),
                              });
                    }, Effect.scoped),
                ),
            );
        }).pipe(Stream.unwrap),
    structure: Effect.fn('Comparison.structure')(function* (before: PDFDocument, after: PDFDocument) {
        const [first, second] = yield* Effect.all([Inspection.document(before), Inspection.document(after)]);
        const differences: readonly { readonly page: number; readonly patch: JsonPatch.JsonPatch }[] = Array.zipWith(first, second, inventoryDiffer.diff)
            .map((patch, page) => ({ page, patch }))
            .filter(({ patch }) => Array.isReadonlyArrayNonEmpty(patch));
        return { pages: { before: first.length, after: second.length }, differences };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
