import { Effect, Option, Record, Schema, SchemaGetter } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { Standard } from '#/conformance/standard';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Ghostscript } from '#/prepress/ghostscript';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = 'distilled.pdf';
const LEVELS = ['1b', '2b', '3b', 'x1a', 'x3', 'x4'] as const satisfies readonly (typeof Standard.Type)[];
const FAMILIES: Partial<Record<Effect.Success<ReturnType<typeof Standard.facts>>['family'], { readonly device: string; readonly subtype: string; readonly info: (document: PDFDocument, properties: Readonly<Record<string, string>>) => Readonly<Record<string, PDFObject>> }>> = {
    A: { device: 'PDFA', subtype: 'GTS_PDFA1', info: () => ({}) },
    X: { device: 'PDFX', subtype: 'GTS_PDFX', info: (document, properties) => ({ ...Record.map(properties, (text) => document.newString(text)), Trapped: document.newName('False') }) },
};

// --- [MODELS] --------------------------------------------------------------------------

const Name = <const L extends readonly [string, ...string[]]>(literals: L) =>
    Schema.Literals(literals).pipe(
        Schema.decodeTo(Schema.Struct({ name: Schema.Literals(literals) }), {
            decode: SchemaGetter.transform((name) => ({ name })),
            encode: SchemaGetter.transform(({ name }) => name),
        }),
    );
const Downsample = Name(['Subsample', 'Average', 'Bicubic']);
const ImageFilter = Name(['DCTEncode', 'FlateEncode']);
const Resolution = Schema.Int.check(Schema.isGreaterThan(0));

class OutputIntent extends Schema.Opaque<OutputIntent>()(
    Schema.Struct({
        standard: Schema.Literals(LEVELS),
        DestOutputProfile: Schema.Uint8Array,
        OutputConditionIdentifier: Schema.String,
        OutputCondition: Schema.optionalKey(Schema.String),
        RegistryName: Schema.optionalKey(Schema.String),
        Info: Schema.optionalKey(Schema.String),
    }),
) {}

class Parameters extends Schema.Opaque<Parameters>()(
    Schema.Struct({
        PDFSETTINGS: Schema.optionalKey(Name(['screen', 'ebook', 'printer', 'prepress', 'default'])),
        CompatibilityLevel: Schema.optionalKey(Schema.Literals([1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 2])),
        ColorConversionStrategy: Schema.optionalKey(Name(['LeaveColorUnchanged', 'Gray', 'RGB', 'CMYK', 'UseDeviceIndependentColor'])),
        ProcessColorModel: Schema.optionalKey(Name(['DeviceGray', 'DeviceRGB', 'DeviceCMYK'])),
        OutputICCProfile: Schema.optionalKey(
            Schema.Uint8Array.pipe(
                Schema.decodeTo(Schema.Struct({ file: Schema.Uint8Array }), {
                    decode: SchemaGetter.transform((file) => ({ file })),
                    encode: SchemaGetter.transform(({ file }) => file),
                }),
            ),
        ),
        OutputIntent: Schema.optionalKey(OutputIntent),
        PDFACompatibilityPolicy: Schema.optionalKey(Schema.Literals([0, 1, 2])),
        EmbedAllFonts: Schema.optionalKey(Schema.Boolean),
        SubsetFonts: Schema.optionalKey(Schema.Boolean),
        DownsampleColorImages: Schema.optionalKey(Schema.Boolean),
        ColorImageResolution: Schema.optionalKey(Resolution),
        ColorImageDownsampleType: Schema.optionalKey(Downsample),
        AutoFilterColorImages: Schema.optionalKey(Schema.Boolean),
        ColorImageFilter: Schema.optionalKey(ImageFilter),
        DownsampleGrayImages: Schema.optionalKey(Schema.Boolean),
        GrayImageResolution: Schema.optionalKey(Resolution),
        GrayImageDownsampleType: Schema.optionalKey(Downsample),
        AutoFilterGrayImages: Schema.optionalKey(Schema.Boolean),
        GrayImageFilter: Schema.optionalKey(ImageFilter),
        DownsampleMonoImages: Schema.optionalKey(Schema.Boolean),
        MonoImageResolution: Schema.optionalKey(Resolution),
        MonoImageDownsampleType: Schema.optionalKey(Downsample),
        MonoImageFilter: Schema.optionalKey(Name(['CCITTFaxEncode', 'FlateEncode', 'RunLengthEncode'])),
    }).check(Schema.makeFilter(({ OutputIntent: intent, OutputICCProfile: profile }) => intent === undefined || profile === undefined || 'OutputICCProfile absent beside OutputIntent, as the intent DestOutputProfile is the output profile')),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const distill = Effect.fn('Distiller.distill')(function* (bytes: Uint8Array, parameters: typeof Parameters.Encoded) {
    const { OutputIntent: intent, ...distiller } = yield* Schema.decodeEffect(Parameters)(parameters);
    const mupdf = yield* Document.mupdf;
    const input = yield* Effect.option(Document.acquire(() => mupdf.Document.openDocument(bytes, ''), 'distiller input'));
    const tagged = input.pipe(
        Option.flatMapNullishOr((document) => document.asPDF()),
        Option.exists((document) => {
            const catalog = document.getTrailer().get('Root');
            return !catalog.get('StructTreeRoot').isNull() || catalog.get('MarkInfo').get('Marked').asBoolean();
        }),
    );
    yield* Effect.when(PdfError.of({ _tag: 'Unsupported', engine: 'ghostscript' }, 'tagged document')(), Effect.succeed(tagged));
    const target = yield* Option.fromUndefinedOr(intent).pipe(
        Option.map((wanted) =>
            Effect.flatMap(Standard.facts(wanted.standard), ({ family, part }) =>
                Option.fromUndefinedOr(FAMILIES[family]).pipe(
                    Effect.fromOption,
                    Effect.orDie,
                    Effect.map((row) => ({ wanted, part, ...row })),
                ),
            ),
        ),
        Effect.transposeOption,
    );
    const { files } = yield* Ghostscript.run({
        device: 'pdfwrite',
        input: bytes,
        output: OUTPUT,
        parameters: { ...distiller, ...Option.match(target, { onNone: () => ({}), onSome: ({ device, part, wanted }) => ({ [device]: part, OutputICCProfile: { file: wanted.DestOutputProfile } }) }) },
    });
    const written = yield* Effect.fromOption(Record.get(files, OUTPUT)).pipe(Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'ghostscript' }, 'distilled document')));
    return yield* Option.match(target, {
        onNone: () => Effect.succeed(written),
        onSome: Effect.fnUntraced(function* ({ wanted: { standard, DestOutputProfile: profile, ...condition }, subtype, info }) {
            const document = yield* Document.open(written);
            const { properties } = yield* Schema.encodeEffect(Standard.Claim)(standard).pipe(Effect.orDie);
            const space = yield* Document.acquire(() => new mupdf.ColorSpace(profile, subtype), 'output intent profile', { _tag: 'Malformed' });
            yield* Effect.try({
                try: () => {
                    const declared = document.addObject({ Type: 'OutputIntent', S: subtype, DestOutputProfile: document.addStream(profile, { N: space.getNumberOfComponents() }) });
                    Record.toEntries<string, string>(condition).forEach(([key, text]) => {
                        declared.put(key, document.newString(text));
                    });
                    document.getTrailer().get('Root').put('OutputIntents', [declared]);
                    const dictionary = Option.getOrElse(
                        Option.liftPredicate(document.getTrailer().get('Info'), (held) => !held.isNull()),
                        () => document.addObject({}),
                    );
                    document.getTrailer().put('Info', dictionary);
                    Record.toEntries(info(document, properties)).forEach(([key, value]) => {
                        dictionary.put(key, value);
                    });
                },
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, 'output intent'),
            });
            return yield* Document.save(document);
        }),
    });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Distiller = { Parameters, OutputIntent, distill } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Distiller };
