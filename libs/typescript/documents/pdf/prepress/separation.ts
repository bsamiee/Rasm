import { Array, Effect, Number, Option, Order, Record, Schema, SchemaGetter } from 'effect';
import { Raster } from '#/content/raster';
import type { Document } from '#/document';
import { Ghostscript } from '#/engines/ghostscript';
import { Mupdf } from '#/engines/mupdf';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FILE = { prefix: 'page-', suffix: '.tif' } as const;
const SAMPLE_MAX = 0xff;

// --- [TYPES] ---------------------------------------------------------------------------

const Plate = Schema.TaggedUnion({ Process: { ink: Schema.Literals(['Cyan', 'Magenta', 'Yellow', 'Black']) }, Spot: { name: Schema.String } });

const Colorant = Schema.String.pipe(
    Schema.decodeTo(Plate, { decode: SchemaGetter.transform((name) => (Schema.is(Plate.cases.Process.fields.ink)(name) ? { _tag: 'Process' as const, ink: name } : { _tag: 'Spot' as const, name })), encode: SchemaGetter.transform(Plate.match({ Process: ({ ink }) => ink, Spot: ({ name }) => name })) }),
);

const Options = Schema.Struct({ resolution: Raster.Options.fields.resolution, pages: Schema.optionalKey(Schema.Natural.pipe(Schema.NonEmptyArray)) });

class Separation extends Schema.Class<Separation, { readonly brand: unique symbol }>('Separation')({ page: Schema.Natural, composite: Schema.Uint8Array, plates: Schema.Array(Schema.Struct({ plate: Plate, tiff: Schema.Uint8Array })) }) {
    static readonly Plate = Plate;
    static readonly Options = Options;

    static readonly render = Effect.fn('Separation.render')(function* (document: Document, options: typeof Options.Type) {
        const { resolution, pages = document.indices } = yield* decodeOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'separation options')));
        const selected = Array.dedupe(Array.sort(pages, Order.Number));
        yield* Effect.forEach(selected, (index) => Effect.scoped(document.page(index)), { discard: true });
        const { files } = yield* Ghostscript.run({ device: 'tiffsep', input: yield* document.decrypted, output: `${FILE.prefix}%d${FILE.suffix}`, parameters: { DEVICEXRESOLUTION: resolution, DEVICEYRESOLUTION: resolution, PageList: selected.map(Number.increment).join(',') } });
        const written = Record.toEntries(files);
        const plates = Map.groupBy(
            written.flatMap(([name, tiff]) => Option.toArray(decodeSeparation(name)).map(([, ordinal, , plate]) => ({ ordinal, plate, tiff }))),
            ({ ordinal }) => ordinal,
        );
        const composites = Array.sortWith(
            written.flatMap(([name, composite]) => Option.toArray(decodeComposite(name)).map(([, ordinal]) => ({ ordinal, composite }))),
            ({ ordinal }) => ordinal,
            Order.Number,
        );
        return Array.zipWith(composites, selected, ({ ordinal, composite }, page) => Separation.make({ page, composite, plates: (plates.get(ordinal) ?? []).map(({ plate, tiff }) => ({ plate, tiff })) }));
    });

    readonly coverage = Effect.fn('Separation.coverage')({ self: this }, function* (this: Separation, { limit = 0 }: { readonly limit?: number } = {}) {
        const engine = yield* Mupdf.load;
        return yield* engine.attempt(`page ${this.page + 1} ink coverage`, ({ Image }, own) => {
            const inks = this.plates.map(({ plate, tiff }) => {
                const pixmap = own(own(new Image(tiff)).toPixmap());
                pixmap.invert();
                return { plate, samples: pixmap.getPixels().slice() };
            });
            const total = new Uint16Array(inks[0]?.samples.length ?? 0);
            inks.forEach(({ samples }) =>
                samples.forEach((sample, pixel) => {
                    total[pixel] = (total[pixel] ?? 0) + sample;
                }),
            );
            return { plates: inks.map(({ plate, samples }) => ({ plate, ...measured(samples, 0) })), total: measured(total, limit * SAMPLE_MAX) };
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Schema.toType(Options));
const decodeComposite = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, FILE.suffix]));
const decodeSeparation = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, '(', Colorant, `)${FILE.suffix}`]));

const measured = (samples: Uint8ClampedArray | Uint16Array, above: number) => {
    const stats = { sum: 0, peak: 0, count: 0 };
    samples.forEach((sample) => {
        stats.sum += sample;
        stats.peak = Math.max(stats.peak, sample);
        stats.count += sample > above ? 1 : 0;
    });
    const pixels = Math.max(1, samples.length);
    return { mean: stats.sum / (pixels * SAMPLE_MAX), peak: stats.peak / SAMPLE_MAX, area: stats.count / pixels };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Separation };
