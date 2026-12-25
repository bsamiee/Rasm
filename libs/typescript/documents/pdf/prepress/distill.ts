import { Array, Effect, Option, Record, Schema, String, Struct } from 'effect';
import type { Standard } from '#/conformance/standard';
import { PdfDocument } from '#/document';
import { Ghostscript } from '#/engines/ghostscript';
import { PdfError } from '#/errors';
import { Metadata } from '#/interchange/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const TARGETS = {
    '1b': { definition: { PDFA: 1 }, subtype: 'GTS_PDFA1', info: {} },
    '2b': { definition: { PDFA: 2 }, subtype: 'GTS_PDFA1', info: {} },
    '3b': { definition: { PDFA: 3 }, subtype: 'GTS_PDFA1', info: {} },
    x1a: { definition: { PDFX: 1 }, subtype: 'GTS_PDFX', info: { Trapped: 'False' } },
    x3: { definition: { PDFX: 3 }, subtype: 'GTS_PDFX', info: { Trapped: 'False' } },
    x4: { definition: { PDFX: 4 }, subtype: 'GTS_PDFX', info: { Trapped: 'False' } },
} as const satisfies Partial<Record<Standard, { readonly definition: Readonly<Record<string, number>>; readonly subtype: string; readonly info: typeof Metadata.Info.Type }>>;
const POLICIES = { Keep: 0, Omit: 1, Abort: 2 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const OutputIntent = Schema.Struct({ standard: Schema.Literals(Struct.keys(TARGETS)), profile: Schema.Uint8Array, identifier: Schema.String, condition: Schema.optionalKey(Schema.String), registry: Schema.optionalKey(Schema.String), info: Schema.optionalKey(Schema.String) });

const Images = <const Filters extends readonly [string, ...string[]]>(filters: Filters) =>
    Schema.Struct({
        downsample: Schema.optionalKey(Schema.Boolean),
        method: Schema.optionalKey(Schema.Literals(['Subsample', 'Average', 'Bicubic'])),
        resolution: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey),
        filter: Schema.optionalKey(Schema.Literals(filters)),
        autoFilter: Schema.optionalKey(Schema.Boolean),
    });

const Options = Schema.Struct({
    preset: Schema.optionalKey(Schema.Literals(['screen', 'ebook', 'printer', 'prepress', 'default'])),
    version: Schema.optionalKey(Schema.Literals([1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 2])),
    colorConversion: Schema.optionalKey(Schema.Literals(['LeaveColorUnchanged', 'Gray', 'RGB', 'CMYK', 'UseDeviceIndependentColor'])),
    processColorModel: Schema.optionalKey(Schema.Literals(['DeviceGray', 'DeviceRGB', 'DeviceCMYK'])),
    output: Schema.optionalKey(Schema.Union([Schema.Uint8Array, OutputIntent])),
    violations: Schema.optionalKey(Schema.Literals(Struct.keys(POLICIES))),
    embedFonts: Schema.optionalKey(Schema.Boolean),
    subsetFonts: Schema.optionalKey(Schema.Boolean),
    images: Schema.optionalKey(Schema.Struct({ color: Schema.optionalKey(Images(['DCTEncode', 'FlateEncode'])), gray: Schema.optionalKey(Images(['DCTEncode', 'FlateEncode'])), mono: Schema.optionalKey(Images(['CCITTFaxEncode', 'FlateEncode', 'RunLengthEncode'])) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Schema.toType(Options));

const named = Option.map((name: string) => ({ name }));

const parameters = ({ preset, version, colorConversion, processColorModel, violations, embedFonts, subsetFonts, images = {} }: typeof Options.Type) =>
    Record.getSomes<string, NonNullable<Parameters<typeof Ghostscript.run>[0]['parameters']>[string]>({
        PDFSETTINGS: named(Option.fromUndefinedOr(preset)),
        CompatibilityLevel: Option.fromUndefinedOr(version),
        ColorConversionStrategy: named(Option.fromUndefinedOr(colorConversion)),
        ProcessColorModel: named(Option.fromUndefinedOr(processColorModel)),
        PDFACompatibilityPolicy: Option.map(Option.fromUndefinedOr(violations), (policy) => POLICIES[policy]),
        EmbedAllFonts: Option.fromUndefinedOr(embedFonts),
        SubsetFonts: Option.fromUndefinedOr(subsetFonts),
        ...Object.fromEntries(
            Struct.keys(images).flatMap((name) => {
                const kind = String.capitalize(name);
                const { downsample, method, resolution, filter, autoFilter } = images[name] ?? {};
                return Record.toEntries<string, Option.Option<boolean | number | { readonly name: string }>>({
                    [`Downsample${kind}Images`]: Option.fromUndefinedOr(downsample),
                    [`${kind}ImageDownsampleType`]: named(Option.fromUndefinedOr(method)),
                    [`${kind}ImageResolution`]: Option.fromUndefinedOr(resolution),
                    [`${kind}ImageFilter`]: named(Option.fromUndefinedOr(filter)),
                    [`AutoFilter${kind}Images`]: Option.fromUndefinedOr(autoFilter),
                });
            }),
        ),
    });

const distill = Object.assign(
    Effect.fn('distill')(function* (source: PdfDocument | { readonly postScript: Uint8Array }, options: typeof Options.Type = {}) {
        const decoded = yield* decodeOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'distilling options')));
        const input = yield* source instanceof PdfDocument
            ? source.use('structure tags', (pdf) => !pdf.getTrailer().get('Root', 'StructTreeRoot').isNull() || pdf.getTrailer().get('Root', 'MarkInfo', 'Marked').asBoolean()).pipe(Effect.flatMap((tagged) => (tagged ? PdfError.of({ _tag: 'Unsupported', engine: 'ghostscript' }, 'tagged document') : source.decrypted)))
            : Effect.succeed(source.postScript);
        const { output } = decoded;
        const intent = output === undefined || output instanceof Uint8Array ? [] : [output];
        const definition = output === undefined || output instanceof Uint8Array ? {} : TARGETS[output.standard].definition;
        const profile = output instanceof Uint8Array ? output : output?.profile;
        const { files } = yield* Ghostscript.run({ device: 'pdfwrite', input, output: 'distilled.pdf', parameters: { ...parameters(decoded), ...definition, ...(profile !== undefined && { OutputICCProfile: { file: profile } }) } });
        const written = yield* Effect.fromOption(Array.head(Record.values(files)), () => PdfError.of({ _tag: 'Failed', engine: 'ghostscript' }, 'distilled document'));
        const document = yield* PdfDocument.open(written);
        yield* Effect.forEach(
            intent,
            Effect.fnUntraced(function* ({ standard, profile: bytes, identifier, condition, registry, info }) {
                const target = TARGETS[standard];
                yield* document.use(
                    'output intent',
                    (pdf, { ColorSpace }, own) => {
                        const texts = Record.getSomes({ OutputConditionIdentifier: Option.some(identifier), OutputCondition: Option.fromUndefinedOr(condition), RegistryName: Option.fromUndefinedOr(registry), Info: Option.fromUndefinedOr(info) });
                        const entry = pdf.addObject({ Type: 'OutputIntent', S: target.subtype, DestOutputProfile: pdf.addStream(bytes, { N: own(new ColorSpace(bytes, target.subtype)).getNumberOfComponents() }), ...Record.map(texts, (text) => pdf.newString(text)) });
                        pdf.getTrailer().get('Root').put('OutputIntents', [entry]);
                    },
                    { _tag: 'Malformed' },
                );
                yield* Metadata.write(document, { info: target.info, claims: [standard] });
            }),
            { discard: true },
        );
        return document;
    }),
    { Options },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { distill };
