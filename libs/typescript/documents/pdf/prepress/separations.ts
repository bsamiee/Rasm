import { Array, Cause, Effect, Number, Option, Order, Record, Schema, SchemaGetter } from 'effect';
import { Raster } from '#/content/raster';
import { Document } from '#/document';
import { Ghostscript } from '#/prepress/ghostscript';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INKS = ['Cyan', 'Magenta', 'Yellow', 'Black'] as const;
const FILE = { prefix: 'page-', suffix: '.tif' } as const;
const SAMPLE_MAX = 0xff;

// --- [MODELS] --------------------------------------------------------------------------

const Plate = Schema.TaggedUnion({ Process: { ink: Schema.Literals(INKS) }, Spot: { name: Schema.String } });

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
        pages: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.NonEmptyArray)),
    }),
) {}

class Coverage extends Schema.Opaque<Coverage>()(Schema.Struct({ ...Options.fields, limit: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (samples: Uint8ClampedArray<ArrayBuffer> | Uint16Array<ArrayBuffer>, above: number) => ({
    mean: Number.sumAll(samples) / (samples.length * SAMPLE_MAX),
    peak: Iterator.from(samples).reduce((peak, sample) => Math.max(peak, sample), 0) / SAMPLE_MAX,
    area:
        Iterator.from(samples)
            .filter((sample) => sample > above)
            .reduce(Number.increment, 0) / samples.length,
});

const plates = Effect.fn('Separations.plates')(function* (bytes: Uint8Array, options: Options) {
    const { resolution, pages } = yield* Schema.decodeEffect(Options)(options);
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
            Schema.decodeUnknownOption(Output.Composite)(name).pipe(
                Option.map(([, ordinal]) => ({ ordinal, tiff })),
                Option.toArray,
            ),
        ),
        Order.mapInput(Order.Number, ({ ordinal }: { readonly ordinal: number }) => ordinal),
    );
    const separations = Array.flatMap(written, ([name, tiff]) =>
        Schema.decodeUnknownOption(Output.Separation)(name).pipe(
            Option.map(([, ordinal, , plate]) => ({ ordinal, plate, tiff })),
            Option.toArray,
        ),
    );
    const indices = Option.getOrElse(selected, () => composites.map((_, index) => index));
    const missing = indices.slice(composites.length);
    yield* Effect.when(new Cause.NoSuchElementError(`page indices ${missing.join(', ')} outside the document`), Effect.succeed(Array.isArrayNonEmpty(missing)));
    return Array.zipWith(composites, indices, ({ ordinal, tiff }, page) => ({
        page,
        composite: tiff,
        plates: separations.filter((separation) => separation.ordinal === ordinal).map(({ plate, tiff: separation }) => ({ plate, tiff: separation })),
    }));
});

const coverage = Effect.fn('Separations.coverage')(function* (bytes: Uint8Array, options: Coverage) {
    const { limit = 0, ...rendered } = yield* Schema.decodeEffect(Coverage)(options);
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
                    const samples = pixmap.getPixels().slice();
                    return { plate, samples, view: new DataView(samples.buffer) };
                }),
            );
            const total = Uint16Array.from({ length: image.getWidth() * image.getHeight() }, (_, pixel) => inks.reduce((sum, { view }) => sum + view.getUint8(pixel), 0));
            return { page, plates: inks.map(({ plate, samples }) => ({ plate, ...measure(samples, 0) })), total: measure(total, limit * SAMPLE_MAX) };
        }).pipe(Effect.scoped),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Separations = { Plate, Options, Coverage, plates, coverage } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Separations };
