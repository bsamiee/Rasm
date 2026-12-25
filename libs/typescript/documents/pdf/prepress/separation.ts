import { Array, Effect, Number, Option, Order, Record, Schema, SchemaGetter } from 'effect';
import { Raster } from '#/content/raster';
import type { PdfDocument } from '#/document';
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

    static readonly render = Effect.fn('Separation.render')(function* (document: PdfDocument, options: typeof Options.Type) {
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
            const pixmaps = this.plates.map(({ tiff }) => {
                const pixmap = own(own(new Image(tiff)).toPixmap());
                pixmap.invert();
                return pixmap;
            });
            const { inks, total } = tallied(pixmaps.map((pixmap) => pixmap.getPixels()));
            return { plates: Array.zipWith(this.plates, inks, ({ plate }, counts) => ({ plate, ...measured(counts, 0) })), total: measured(total, limit * SAMPLE_MAX) };
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Schema.toType(Options));
const decodeComposite = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, FILE.suffix]));
const decodeSeparation = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([FILE.prefix, Schema.Int, '(', Colorant, `)${FILE.suffix}`]));

const tallied = (sheets: readonly Uint8ClampedArray[]) => {
    const levels = SAMPLE_MAX + 1;
    const inks = new Uint32Array(sheets.length * levels);
    const total = new Uint32Array(sheets.length * SAMPLE_MAX + 1);
    sheets[0]?.forEach((_, pixel) => {
        const sum = sheets.reduce((held, samples, sheet) => {
            const sample = samples[pixel] ?? 0;
            const at = sheet * levels + sample;
            inks[at] = (inks[at] ?? 0) + 1;
            return held + sample;
        }, 0);
        total[sum] = (total[sum] ?? 0) + 1;
    });
    return { inks: sheets.map((_, sheet) => inks.subarray(sheet * levels, (sheet + 1) * levels)), total };
};

const measured = (counts: Uint32Array, above: number) => {
    const { pixels, sum, area } = counts.reduce((held, count, level) => ({ pixels: held.pixels + count, sum: held.sum + count * level, area: held.area + (level > above ? count : 0) }), { pixels: 0, sum: 0, area: 0 });
    const over = Math.max(1, pixels);
    return {
        mean: sum / (over * SAMPLE_MAX),
        peak:
            Math.max(
                0,
                counts.findLastIndex((count) => count > 0),
            ) / SAMPLE_MAX,
        area: area / over,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Separation };
