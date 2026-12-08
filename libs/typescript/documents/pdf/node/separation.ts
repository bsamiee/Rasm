import { Array, Context, Effect, Layer, Option, Record, Schema, UndefinedOr } from 'effect';
import { PdfError } from '#/errors';
import { Ghostscript } from '#/ghostscript';
import { Raster } from '#/raster';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATE_FILE = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;

const STANDARDS = {
    none: { parameters: {}, compatibility: 1.6 },
    pdfx: { parameters: { PDFX: true }, compatibility: 1.6 },
    'pdfa-1b': { parameters: { PDFA: 1, PDFACompatibilityPolicy: 1 }, compatibility: 1.4 },
    'pdfa-2b': { parameters: { PDFA: 2, PDFACompatibilityPolicy: 1 }, compatibility: 1.6 },
    'pdfa-3b': { parameters: { PDFA: 3, PDFACompatibilityPolicy: 1 }, compatibility: 1.6 },
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/node/separation/PdfSeparation', {
    make: Effect.succeed({
        separatePlates: (bytes: Uint8Array, { dpi = 150, firstPage = 1, lastPage }: { readonly dpi?: number; readonly firstPage?: number; readonly lastPage?: number } = {}) =>
            Effect.fromResult(Schema.decodeResult(Raster.Options.fields.resolution)(dpi)).pipe(
                Effect.andThen(
                    Ghostscript.run({
                        device: 'tiffsep',
                        input: bytes,
                        output: 'page-%03d.tif',
                        parameters: { DEVICEXRESOLUTION: dpi, DEVICEYRESOLUTION: dpi, FirstPage: firstPage, ...Record.getSomes({ LastPage: Option.fromUndefinedOr(lastPage) }) },
                    }),
                ),
                Effect.map(({ files }) => Array.flatMapNullishOr(Record.toEntries(files), ([name, tiff]) => UndefinedOr.map(PLATE_FILE.exec(name)?.groups, ({ page, plate }) => ({ pageIndex: firstPage + Number(page) - 2, plate: Option.fromUndefinedOr(plate), tiff })))),
                Effect.withSpan('PdfSeparation.separatePlates'),
            ),
        convert: Effect.fn('PdfSeparation.convert')(function* (
            bytes: Uint8Array,
            {
                colorStrategy = 'CMYK',
                standard = 'none',
                compatibilityLevel = STANDARDS[standard].compatibility,
                outputProfile,
            }: { readonly colorStrategy?: 'LeaveColorUnchanged' | 'CMYK' | 'RGB' | 'Gray'; readonly standard?: keyof typeof STANDARDS; readonly compatibilityLevel?: 1.4 | 1.5 | 1.6 | 1.7; readonly outputProfile?: Uint8Array } = {},
        ) {
            const { files } = yield* Ghostscript.run({
                device: 'pdfwrite',
                input: bytes,
                output: 'converted.pdf',
                parameters: {
                    CompatibilityLevel: compatibilityLevel,
                    ColorConversionStrategy: colorStrategy,
                    ...STANDARDS[standard].parameters,
                    ...Record.getSomes({
                        ProcessColorModel: Option.map(
                            Option.liftPredicate(colorStrategy, (strategy) => strategy !== 'LeaveColorUnchanged'),
                            (strategy) => ({ name: `Device${strategy}` }),
                        ),
                    }),
                    ...Record.getSomes({ OutputICCProfile: Option.map(Option.fromUndefinedOr(outputProfile), (file) => ({ file })) }),
                },
            });
            return yield* Effect.fromOption(Record.get(files, 'converted.pdf')).pipe(Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, 'PdfSeparation.convert')));
        }),
    }),
}) {
    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
