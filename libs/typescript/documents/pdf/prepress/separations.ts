import { Box } from '@rasm/vector/primitives/box';
import { Array, Cause, Effect, Number, Option, Order, Record, Schema, SchemaGetter } from 'effect';
import { Raster } from '#/content/raster';
import { Document } from '#/document';
import { Ghostscript } from '#/prepress/ghostscript';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = { prefix: 'page-', suffix: '.tif' } as const;
const SAMPLE_MAX = 0xff;

// --- [MODELS] --------------------------------------------------------------------------

const Plate = Schema.TaggedUnion({ Process: { ink: Schema.Literals(['Cyan', 'Magenta', 'Yellow', 'Black']) }, Spot: { name: Schema.String } });

const Colorant = Schema.String.pipe(
    Schema.decodeTo(Plate, {
        decode: SchemaGetter.transform((name) => (Schema.is(Plate.cases.Process.fields.ink)(name) ? { _tag: 'Process' as const, ink: name } : { _tag: 'Spot' as const, name })),
        encode: SchemaGetter.transform(Plate.match({ Process: ({ ink }) => ink, Spot: ({ name }) => name })),
    }),
);

const Output = {
    Composite: Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, FILE.suffix]),
    Separation: Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, '(', Colorant, `)${FILE.suffix}`]),
};

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        resolution: Raster.Options.fields.resolution,
        pages: Schema.optionalKey(Schema.Natural.pipe(Schema.NonEmptyArray)),
    }),
) {}

class Coverage extends Schema.Opaque<Coverage>()(Schema.Struct({ ...Options.fields, limit: Schema.optionalKey(Box.Extent) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Options);
const decodeComposite = Schema.decodeUnknownOption(Output.Composite);
const decodeSeparation = Schema.decodeUnknownOption(Output.Separation);
const decodeCoverage = Schema.decodeEffect(Coverage);

const measure = (samples: Uint8ClampedArray<ArrayBuffer> | Uint16Array<ArrayBuffer>, above: number) => {
    const stats = { sum: 0, peak: 0, count: 0 };
    samples.forEach((sample) => {
        stats.sum += sample;
        stats.peak = Math.max(stats.peak, sample);
        stats.count += sample > above ? 1 : 0;
    });
    return samples.length === 0 ? { mean: 0, peak: 0, area: 0 } : { mean: stats.sum / (samples.length * SAMPLE_MAX), peak: stats.peak / SAMPLE_MAX, area: stats.count / samples.length };
};

const plates = Effect.fn('Separations.plates')(function* (bytes: Uint8Array, options: Options) {
    const { resolution, pages } = yield* decodeOptions(options);
    const selected = Option.map(Option.fromUndefinedOr(pages), (indices) => Array.dedupe(Array.sort(indices, Order.Number)));
    const { files } = yield* Ghostscript.run({
        device: 'tiffsep',
        input: bytes,
        output: `${FILE.prefix}%d${FILE.suffix}`,
        parameters: { DEVICEXRESOLUTION: resolution, DEVICEYRESOLUTION: resolution, ...Record.getSomes({ PageList: Option.map(selected, (indices) => indices.map(Number.increment).join(',')) }) },
    });
    const written = Record.toEntries(files);
    const composites = Array.sort(
        Array.flatMap(written, ([name, tiff]) =>
            decodeComposite(name).pipe(
                Option.map(([, ordinal]) => ({ ordinal, tiff })),
                Option.toArray,
            ),
        ),
        Order.mapInput(Order.Number, ({ ordinal }: { readonly ordinal: number }) => ordinal),
    );
    const separations = Array.flatMap(written, ([name, tiff]) =>
        decodeSeparation(name).pipe(
            Option.map(([, ordinal, , plate]) => ({ ordinal, plate, tiff })),
            Option.toArray,
        ),
    );
    const indices = Option.getOrElse(selected, () => composites.map((_, index) => index));
    yield* Array.match(indices.slice(composites.length), { onEmpty: () => Effect.void, onNonEmpty: (missing) => new Cause.NoSuchElementError(`page indices ${missing.join(', ')} outside 0..${composites.length - 1}`) });
    return Array.zipWith(composites, indices, ({ ordinal, tiff }, page) => ({
        page,
        composite: tiff,
        plates: separations.filter((separation) => separation.ordinal === ordinal).map(({ plate, tiff: separation }) => ({ plate, tiff: separation })),
    }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Separations = {
    Plate,
    Options,
    Coverage,
    plates,
    coverage: Effect.fn('Separations.coverage')(function* (bytes: Uint8Array, options: Coverage) {
        const { limit = 0, ...rendered } = yield* decodeCoverage(options);
        const mupdf = yield* Document.mupdf;
        const sheets = yield* plates(bytes, rendered);
        return yield* Effect.forEach(sheets, ({ page, composite, plates: separations }) =>
            Effect.gen(function* () {
                const image = yield* Document.acquire(() => new mupdf.Image(composite), `page ${page + 1} composite`);
                const inks = yield* Effect.forEach(
                    separations,
                    Effect.fnUntraced(function* ({ plate, tiff }) {
                        const separation = yield* Document.acquire(() => new mupdf.Image(tiff), `page ${page + 1} separation`);
                        const pixmap = yield* Document.acquire(
                            () => {
                                const inked = separation.toPixmap();
                                inked.invert();
                                return inked;
                            },
                            `page ${page + 1} separation`,
                        );
                        return { plate, samples: pixmap.getPixels().slice() };
                    }),
                );
                const total = new Uint16Array(image.getWidth() * image.getHeight());
                inks.forEach(({ samples }) => {
                    samples.forEach((sample, pixel) => {
                        total[pixel] = (total[pixel] ?? 0) + sample;
                    });
                });
                return { page, plates: inks.map(({ plate, samples }) => ({ plate, ...measure(samples, 0) })), total: measure(total, limit * SAMPLE_MAX) };
            }).pipe(Effect.scoped),
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Separations };
