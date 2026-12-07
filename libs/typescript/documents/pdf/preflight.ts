import { inflateSync } from 'node:zlib';
import { Array, Boolean, Context, Effect, Layer, Match, Option, Schema } from 'effect';
import type { CheckOnlyLevel, KuraCheckResult, Level } from 'kura-pdf';
import { PageError, type SafetyLimitsOptions, validatePdfBytes, ValidationProfile } from 'page-validation-wasm';
import { setInflateImpl, validatePdfUA, validatePdfX } from 'pdfnative';
import { PdfDocument } from '#/document';
import { PdfError } from '#/error';
import { Kura } from '#/kura';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type ProfileId = PreflightReport['profile'];
type FindingSeverity = PreflightFinding['severity'];
type FindingCategory = PreflightFinding['category'];
type FindingSource = PreflightFinding['source'];
type DocumentInspection = Effect.Success<ReturnType<PdfDocument['Service']['inspect']>>;
type PageGeometry = DocumentInspection['pages'][number];
type PageInventory = DocumentInspection['inventories'][number];

interface PrintRuleThresholds {
    readonly requireTrimOrArtBox: boolean;
    readonly minBleedPoints: number;
    readonly requireEmbeddedFonts: boolean;
    readonly warnUnsubsettedFonts: boolean;
    readonly minImageDpi: number;
    readonly minBitmapDpi: number;
    readonly forbidDeviceRgb: boolean;
    readonly requireOutputIntent: boolean;
    readonly maxSpotColors: number;
    readonly forbidTransparency: boolean;
    readonly minHairlinePoints: number;
    readonly forbidUnflattenedWidgets: boolean;
    readonly warnAnnotations: boolean;
    readonly warnOverprint: boolean;
}

interface PreflightRuleSet {
    readonly requireTrimOrArtBox: boolean;
    readonly minBleedPoints: Option.Option<number>;
    readonly requireEmbeddedFonts: boolean;
    readonly warnUnsubsettedFonts: boolean;
    readonly minImageDpi: Option.Option<number>;
    readonly minBitmapDpi: Option.Option<number>;
    readonly forbidDeviceRgb: boolean;
    readonly requireOutputIntent: boolean;
    readonly maxSpotColors: Option.Option<number>;
    readonly forbidTransparency: boolean;
    readonly minHairlinePoints: Option.Option<number>;
    readonly forbidUnflattenedWidgets: boolean;
    readonly warnAnnotations: boolean;
    readonly warnOverprint: boolean;
    readonly runPdfNativeX4: boolean;
    readonly runPdfNativeUa: boolean;
    readonly pageValidationProfile: Option.Option<ValidationProfile>;
    readonly kuraLevel: Option.Option<Level | CheckOnlyLevel>;
}

interface PreflightOptions {
    readonly profile?: ProfileId;
    readonly password?: string;
    readonly kuraEngine?: 'auto' | 'native' | 'wasm';
    readonly kuraCheckLevel?: Level | CheckOnlyLevel;
    readonly includeKura?: boolean;
    readonly rules?: Partial<PrintRuleThresholds>;
    readonly safetyLimits?: Partial<SafetyLimitsOptions>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const THREE_MM_POINTS = Paper.toPoints(3, 'mm');

const BASE_RULES: PreflightRuleSet = {
    requireTrimOrArtBox: false,
    minBleedPoints: Option.none(),
    requireEmbeddedFonts: true,
    warnUnsubsettedFonts: false,
    minImageDpi: Option.none(),
    minBitmapDpi: Option.none(),
    forbidDeviceRgb: false,
    requireOutputIntent: false,
    maxSpotColors: Option.none(),
    forbidTransparency: false,
    minHairlinePoints: Option.none(),
    forbidUnflattenedWidgets: false,
    warnAnnotations: false,
    warnOverprint: false,
    runPdfNativeX4: false,
    runPdfNativeUa: false,
    pageValidationProfile: Option.none(),
    kuraLevel: Option.none(),
};

const PRINT_RULES: PreflightRuleSet = {
    ...BASE_RULES,
    requireTrimOrArtBox: true,
    minBleedPoints: Option.some(THREE_MM_POINTS),
    minImageDpi: Option.some(300),
    requireOutputIntent: true,
    minHairlinePoints: Option.some(0.25),
    forbidUnflattenedWidgets: true,
    warnAnnotations: true,
    warnOverprint: true,
};

const PROFILE_PRESETS = {
    'print-cmyk': { ...PRINT_RULES, warnUnsubsettedFonts: true, minBitmapDpi: Option.some(600), forbidDeviceRgb: true },
    'pdfx-1a': { ...PRINT_RULES, minBitmapDpi: Option.some(600), forbidDeviceRgb: true, forbidTransparency: true, kuraLevel: Option.some('x1a') },
    'pdfx-3': { ...PRINT_RULES, forbidTransparency: true, kuraLevel: Option.some('x3') },
    'pdfx-4': { ...PRINT_RULES, minBitmapDpi: Option.some(600), runPdfNativeX4: true, kuraLevel: Option.some('x4') },
    'pdfx-6': { ...PRINT_RULES, minBitmapDpi: Option.some(600), kuraLevel: Option.some('x6') },
    'pdfa-1a': { ...BASE_RULES, forbidTransparency: true, pageValidationProfile: Option.some(ValidationProfile.PDF_A_1A), kuraLevel: Option.some('1a') },
    'pdfa-1b': { ...BASE_RULES, forbidTransparency: true, pageValidationProfile: Option.some(ValidationProfile.PDF_A_1B), kuraLevel: Option.some('1b') },
    'pdfa-2a': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_2A), kuraLevel: Option.some('2a') },
    'pdfa-2b': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_2B), kuraLevel: Option.some('2b') },
    'pdfa-2u': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_2U), kuraLevel: Option.some('2u') },
    'pdfa-3a': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_3A), kuraLevel: Option.some('3a') },
    'pdfa-3b': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_3B), kuraLevel: Option.some('3b') },
    'pdfa-3u': { ...BASE_RULES, pageValidationProfile: Option.some(ValidationProfile.PDF_A_3U), kuraLevel: Option.some('3u') },
    'pdfa-4': { ...BASE_RULES, kuraLevel: Option.some('4') },
    'pdfua-1': { ...BASE_RULES, runPdfNativeUa: true, pageValidationProfile: Option.some(ValidationProfile.PDF_UA_1) },
    custom: BASE_RULES,
} as const satisfies Record<ProfileId, PreflightRuleSet>;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const Source = Schema.Literals(['mupdf', 'pdfnative', 'page-validation-wasm', 'kura-pdf', 'kura-pdf-wasm']);

class PreflightFinding extends Schema.Opaque<PreflightFinding>()(
    Schema.Struct({
        code: Schema.NonEmptyString,
        severity: Schema.Literals(['error', 'warning', 'info']),
        category: Schema.Literals(['boxes', 'bleed', 'fonts', 'images', 'color', 'transparency', 'hairlines', 'conformance', 'metadata', 'structure']),
        source: Source,
        page: Schema.OptionFromUndefinedOr(NonNegativeInt),
        message: Schema.String,
        guidance: Schema.OptionFromUndefinedOr(Schema.String),
        detail: Schema.OptionFromUndefinedOr(Schema.String),
    }),
) {}

class PreflightReport extends Schema.Opaque<PreflightReport>()(
    Schema.Struct({
        profile: Schema.Literals(['print-cmyk', 'pdfx-1a', 'pdfx-3', 'pdfx-4', 'pdfx-6', 'pdfa-1a', 'pdfa-1b', 'pdfa-2a', 'pdfa-2b', 'pdfa-2u', 'pdfa-3a', 'pdfa-3b', 'pdfa-3u', 'pdfa-4', 'pdfua-1', 'custom']),
        passed: Schema.Boolean,
        summary: Schema.Struct({ errors: NonNegativeInt, warnings: NonNegativeInt, infos: NonNegativeInt, pageCount: NonNegativeInt }),
        engines: Schema.Array(Source),
        findings: Schema.Array(PreflightFinding),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class PdfPreflight extends Context.Service<PdfPreflight>()('@rasm/pdf/preflight/PdfPreflight', {
    make: Effect.gen(function* () {
        setInflateImpl(inflateSync);
        const documents = yield* PdfDocument;
        const kura = yield* Kura.make;

        const run = Effect.fn('PdfPreflight.run')(function* (bytes: Uint8Array, options?: PreflightOptions) {
            const profile: ProfileId = options?.profile ?? 'pdfx-4';
            const rules = resolveRuleSet(profile, options?.rules, options?.kuraCheckLevel);
            const includeKura = options?.includeKura ?? true;
            const kuraLevel = rules.kuraLevel.pipe(Option.filter(() => includeKura));
            const [inspection, nativeX4, nativeUa, wasmFindings, kuraOutcome] = yield* Effect.all(
                [
                    documents.inspect(bytes, { password: options?.password, hairlineThresholdPoints: Option.getOrUndefined(rules.minHairlinePoints) }),
                    rules.runPdfNativeX4 ? runPdfNativeCheck(bytes, validatePdfX, { prefix: 'PDFX4', category: 'conformance', detail: 'PDF/X-4 structural validation failed' }) : Effect.succeed<readonly PreflightFinding[]>([]),
                    rules.runPdfNativeUa ? runPdfNativeCheck(bytes, validatePdfUA, { prefix: 'PDFUA', category: 'structure', detail: 'PDF/UA structural validation failed' }) : Effect.succeed<readonly PreflightFinding[]>([]),
                    Option.match(rules.pageValidationProfile, { onNone: () => Effect.succeed<readonly PreflightFinding[]>([]), onSome: (validationProfile) => runPageValidationCheck(bytes, validationProfile, options?.safetyLimits) }),
                    Option.match(kuraLevel, {
                        onNone: () => Effect.succeed(Option.none<{ readonly engine: 'kura-pdf' | 'kura-pdf-wasm'; readonly findings: readonly PreflightFinding[] }>()),
                        onSome: (level) => kura.check(bytes, level, { engine: options?.kuraEngine, password: options?.password }).pipe(Effect.map(({ engine, result }) => Option.some({ engine, findings: mapKuraFindings(engine, result) }))),
                    }),
                ],
                { concurrency: 'unbounded' },
            );
            const kuraFindings = Option.match(kuraOutcome, { onNone: () => [], onSome: (outcome) => outcome.findings });
            const findings: readonly PreflightFinding[] = [...evaluateInspection(inspection, rules), ...nativeX4, ...nativeUa, ...wasmFindings, ...kuraFindings];
            const engines: readonly FindingSource[] = ['mupdf', ...(rules.runPdfNativeX4 || rules.runPdfNativeUa ? ['pdfnative' as const] : []), ...Option.toArray(rules.pageValidationProfile.pipe(Option.as('page-validation-wasm' as const))), ...Option.toArray(kuraOutcome.pipe(Option.map((outcome) => outcome.engine)))];
            const counts = summarizeFindings(findings);
            return PreflightReport.make({ profile, passed: counts.errors === 0, summary: { ...counts, pageCount: inspection.metadata.pageCount }, engines, findings });
        });

        const isCompliant = Effect.fn('PdfPreflight.isCompliant')(function* (bytes: Uint8Array, options?: PreflightOptions) {
            return (yield* run(bytes, options)).passed;
        });

        return { run, isCompliant } as const;
    }),
}) {
    // --- [SCHEMAS]

    static readonly Finding = PreflightFinding;
    static readonly Report = PreflightReport;

    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfPreflight, PdfPreflight.make);
    static readonly live = PdfPreflight.layer.pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const overrideOption = <Value>(override: Value | undefined, fallback: Option.Option<Value>) => Option.fromUndefinedOr(override).pipe(Option.orElse(() => fallback));

const resolveRuleSet = (profile: ProfileId, overrides?: Partial<PrintRuleThresholds>, kuraCheckLevel?: Level | CheckOnlyLevel): PreflightRuleSet => {
    const preset = PROFILE_PRESETS[profile];
    return {
        ...preset,
        requireTrimOrArtBox: overrides?.requireTrimOrArtBox ?? preset.requireTrimOrArtBox,
        minBleedPoints: overrideOption(overrides?.minBleedPoints, preset.minBleedPoints),
        requireEmbeddedFonts: overrides?.requireEmbeddedFonts ?? preset.requireEmbeddedFonts,
        warnUnsubsettedFonts: overrides?.warnUnsubsettedFonts ?? preset.warnUnsubsettedFonts,
        minImageDpi: overrideOption(overrides?.minImageDpi, preset.minImageDpi),
        minBitmapDpi: overrideOption(overrides?.minBitmapDpi, preset.minBitmapDpi),
        forbidDeviceRgb: overrides?.forbidDeviceRgb ?? preset.forbidDeviceRgb,
        requireOutputIntent: overrides?.requireOutputIntent ?? preset.requireOutputIntent,
        maxSpotColors: overrideOption(overrides?.maxSpotColors, preset.maxSpotColors),
        forbidTransparency: overrides?.forbidTransparency ?? preset.forbidTransparency,
        minHairlinePoints: overrideOption(overrides?.minHairlinePoints, preset.minHairlinePoints),
        forbidUnflattenedWidgets: overrides?.forbidUnflattenedWidgets ?? preset.forbidUnflattenedWidgets,
        warnAnnotations: overrides?.warnAnnotations ?? preset.warnAnnotations,
        warnOverprint: overrides?.warnOverprint ?? preset.warnOverprint,
        kuraLevel: overrideOption(kuraCheckLevel, preset.kuraLevel),
    };
};

const makeFinding = (code: string, severity: FindingSeverity, category: FindingCategory, source: FindingSource, message: string, extra?: { readonly page?: number; readonly guidance?: string; readonly detail?: string }): PreflightFinding =>
    PreflightFinding.make({ code, severity, category, source, message, page: Option.fromUndefinedOr(extra?.page), guidance: Option.fromUndefinedOr(extra?.guidance), detail: Option.fromUndefinedOr(extra?.detail) });

const findingWhen = (condition: boolean, build: () => PreflightFinding): readonly PreflightFinding[] => Boolean.match(condition, { onFalse: () => [], onTrue: () => [build()] });
const findingFromOption = <Value>(option: Option.Option<Value>, build: (value: Value) => readonly PreflightFinding[]): readonly PreflightFinding[] => Option.match(option, { onNone: () => [], onSome: build });

const checkPageBoxes = (page: PageGeometry, rules: PreflightRuleSet): readonly PreflightFinding[] => {
    const { media, bleed, trim, art } = page.boxes;
    const pageNumber = page.pageIndex + 1;
    const outerBleed = Option.getOrElse(bleed, () => media);
    return [
        ...findingWhen(rules.requireTrimOrArtBox && Option.isNone(trim) && Option.isNone(art), () =>
            makeFinding('MISSING_TRIM_OR_ART_BOX', 'error', 'boxes', 'mupdf', `Page ${pageNumber} lacks both /TrimBox and /ArtBox.`, { page: page.pageIndex, guidance: 'Define an explicit /TrimBox specifying finished page dimensions after cutting.' }),
        ),
        ...findingWhen(Option.isSome(trim) && Option.isSome(art), () => makeFinding('BOTH_TRIM_AND_ART_BOX', 'warning', 'boxes', 'mupdf', `Page ${pageNumber} defines both /TrimBox and /ArtBox (PDF/X allows only one).`, { page: page.pageIndex })),
        ...findingFromOption(bleed, (bleedRect) => findingWhen(!media.contains(bleedRect), () => makeFinding('BLEED_EXCEEDS_MEDIA', 'error', 'boxes', 'mupdf', `Page ${pageNumber} /BleedBox extends outside /MediaBox.`, { page: page.pageIndex }))),
        ...findingFromOption(trim, (trimRect) => findingWhen(!outerBleed.contains(trimRect), () => makeFinding('TRIM_EXCEEDS_BLEED_OR_MEDIA', 'error', 'boxes', 'mupdf', `Page ${pageNumber} /TrimBox extends outside its enclosing /BleedBox or /MediaBox.`, { page: page.pageIndex }))),
        ...findingFromOption(Option.all([rules.minBleedPoints, trim]), ([minBleedPoints, trimRect]) => {
            const smallest = Math.min(trimRect.x0 - outerBleed.x0, trimRect.y0 - outerBleed.y0, outerBleed.x1 - trimRect.x1, outerBleed.y1 - trimRect.y1);
            return findingWhen(smallest + 0.1 < minBleedPoints, () =>
                makeFinding('INSUFFICIENT_BLEED', 'warning', 'bleed', 'mupdf', `Page ${pageNumber} minimum bleed is ${Paper.fromPoints(Math.max(0, smallest), 'mm').toFixed(2)} mm (required ${Paper.fromPoints(minBleedPoints, 'mm').toFixed(2)} mm).`, {
                    page: page.pageIndex,
                    guidance: 'Expand MediaBox/BleedBox outward from TrimBox by at least the required bleed allowance.',
                }),
            );
        }),
    ];
};

const checkPageInventory = (inventory: PageInventory, rules: PreflightRuleSet): readonly PreflightFinding[] => {
    const pageNumber = inventory.pageIndex + 1;
    const fontFindings = inventory.fonts.flatMap((font) => [
        ...findingWhen(rules.requireEmbeddedFonts && !font.embedded, () =>
            makeFinding('FONT_NOT_EMBEDDED', 'error', 'fonts', 'mupdf', `Page ${pageNumber} font "${font.baseFont}" (${font.subtype}) is not embedded.`, { page: inventory.pageIndex, guidance: 'Embed and subset all fonts before print or archival export.' }),
        ),
        ...findingWhen(rules.warnUnsubsettedFonts && font.embedded && !font.subset && font.subtype !== 'Type3', () => makeFinding('FONT_NOT_SUBSETTED', 'info', 'fonts', 'mupdf', `Page ${pageNumber} embedded font "${font.baseFont}" is not subsetted.`, { page: inventory.pageIndex })),
    ]);
    const imageFindings = inventory.images.flatMap((image) => {
        const minimumDpi = Math.min(image.effectiveDpiX, image.effectiveDpiY);
        const required = image.bitsPerComponent === 1 || image.imageMask ? rules.minBitmapDpi.pipe(Option.orElse(() => rules.minImageDpi)) : rules.minImageDpi;
        return findingFromOption(required, (threshold) =>
            findingWhen(minimumDpi > 0 && minimumDpi + 1 < threshold, () =>
                makeFinding('LOW_IMAGE_RESOLUTION', minimumDpi < threshold * 0.5 ? 'error' : 'warning', 'images', 'mupdf', `Page ${pageNumber} image (${image.widthPixels}x${image.heightPixels}px, ${image.colorSpace}) effective resolution is ${Math.round(minimumDpi)} DPI (minimum ${threshold} DPI).`, {
                    page: inventory.pageIndex,
                    guidance: 'Replace with a higher-resolution source image or reduce its placed dimensions.',
                }),
            ),
        );
    });
    const overprintModeDetail = inventory.overprintModes.length > 0 ? ` (OPM: ${inventory.overprintModes.join(', ')})` : '';
    return [
        ...fontFindings,
        ...imageFindings,
        ...findingWhen(rules.forbidDeviceRgb && inventory.hasDeviceRgb, () =>
            makeFinding('DEVICE_RGB_DETECTED', 'error', 'color', 'mupdf', `Page ${pageNumber} paints RGB color content under a CMYK-only print profile.`, { page: inventory.pageIndex, guidance: 'Convert RGB objects and images to the target CMYK ICC output profile.' }),
        ),
        ...findingFromOption(rules.maxSpotColors, (limit) =>
            findingWhen(inventory.spotColors.length > limit, () => makeFinding('SPOT_COLOR_LIMIT_EXCEEDED', 'warning', 'color', 'mupdf', `Page ${pageNumber} uses ${inventory.spotColors.length} spot color(s) (limit ${limit}): ${inventory.spotColors.join(', ')}.`, { page: inventory.pageIndex })),
        ),
        ...findingWhen(rules.forbidTransparency && (inventory.hasTransparency || inventory.hasSoftMask || inventory.blendModes.length > 0), () =>
            makeFinding('TRANSPARENCY_FORBIDDEN', 'error', 'transparency', 'mupdf', `Page ${pageNumber} contains live transparency or non-normal blend modes (${inventory.blendModes.join(', ') || 'alpha/soft-mask'}).`, {
                page: inventory.pageIndex,
                guidance: 'Flatten transparency or target PDF/X-4 / PDF/A-2 which support live transparency.',
            }),
        ),
        ...findingFromOption(rules.minHairlinePoints, (minimumPoints) =>
            findingWhen(inventory.hairlines.length > 0, () =>
                makeFinding('HAIRLINE_STROKE_DETECTED', 'warning', 'hairlines', 'mupdf', `Page ${pageNumber} has ${inventory.hairlines.length} stroke(s) thinner than ${minimumPoints} pt (minimum ${Option.getOrElse(inventory.minStrokePoints, () => 0).toFixed(3)} pt).`, {
                    page: inventory.pageIndex,
                    guidance: `Thicken hairline strokes to at least ${minimumPoints} pt for reliable plate imaging.`,
                }),
            ),
        ),
        ...findingWhen(rules.warnOverprint && inventory.hasOverprint, () =>
            makeFinding('OVERPRINT_ACTIVE', 'warning', 'color', 'mupdf', `Page ${pageNumber} enables overprint graphics state${overprintModeDetail}.`, {
                page: inventory.pageIndex,
                guidance: 'Verify overprint preview on separated plates so white or light artwork does not disappear on press.',
            }),
        ),
        ...findingWhen(rules.forbidUnflattenedWidgets && inventory.hasUnflattenedWidgets, () =>
            makeFinding('UNFLATTENED_WIDGETS', 'error', 'structure', 'mupdf', `Page ${pageNumber} contains unflattened interactive form widget annotation(s).`, {
                page: inventory.pageIndex,
                guidance: 'Flatten interactive form fields via PdfDocument.flattenForm or PdfHandle.bake before press output.',
            }),
        ),
        ...findingWhen(rules.warnAnnotations && inventory.annotationCount > 0, () =>
            makeFinding('UNFLATTENED_ANNOTATIONS', 'warning', 'structure', 'mupdf', `Page ${pageNumber} contains ${inventory.annotationCount} annotation(s) that may not print consistently.`, {
                page: inventory.pageIndex,
                guidance: 'Bake or remove interactive annotations via PdfHandle.bake before print submission.',
            }),
        ),
    ];
};

const evaluateInspection = (inspection: DocumentInspection, rules: PreflightRuleSet): readonly PreflightFinding[] => [
    ...findingWhen(rules.requireOutputIntent && inspection.metadata.outputIntents.length === 0, () =>
        makeFinding('MISSING_OUTPUT_INTENT', 'error', 'color', 'mupdf', 'Document declares no OutputIntent ICC characterization for press reproduction.', { guidance: 'Embed a GTS_PDFX OutputIntent with an ICC output profile (e.g. ISO Coated v2 or GRACoL).' }),
    ),
    ...findingWhen(inspection.metadata.repaired, () => makeFinding('REPAIRED_XREF', 'warning', 'structure', 'mupdf', 'PDF cross-reference table required structural repair on open.', { guidance: 'Rewrite the PDF cleanly before submitting to print or archival workflows.' })),
    ...inspection.pages.flatMap((page) => checkPageBoxes(page, rules)),
    ...inspection.inventories.flatMap((inventory) => checkPageInventory(inventory, rules)),
];

const runPdfNativeCheck = (bytes: Uint8Array, validate: (input: Uint8Array) => { readonly errors: readonly string[]; readonly warnings: readonly string[] }, config: { readonly prefix: string; readonly category: FindingCategory; readonly detail: string }): Effect.Effect<readonly PreflightFinding[], PdfError> =>
    Effect.try({ try: () => validate(bytes), catch: PdfError.of({ _tag: 'Preflight', engine: 'pdfnative', detail: config.detail }, 'PdfPreflight.run') }).pipe(
        Effect.map((result) => [...result.errors.map((message) => makeFinding(`${config.prefix}_STRUCTURAL_ERROR`, 'error', config.category, 'pdfnative', message)), ...result.warnings.map((message) => makeFinding(`${config.prefix}_STRUCTURAL_WARNING`, 'warning', config.category, 'pdfnative', message))]),
    );

const formatPageValidationDetail = (profile: ValidationProfile, error: unknown): string =>
    Match.value(error).pipe(
        Match.when(Match.instanceOf(PageError), (pageError) => {
            const ruleTag = pageError.ruleId === undefined ? '' : `:${pageError.ruleId}`;
            return `page-validation-wasm failed for profile ${profile} [${pageError.kind}${ruleTag}]: ${pageError.message}`;
        }),
        Match.orElse(() => `page-validation-wasm failed for profile ${profile}`),
    );

const runPageValidationCheck = (bytes: Uint8Array, profile: ValidationProfile, safetyLimits?: Partial<SafetyLimitsOptions>): Effect.Effect<readonly PreflightFinding[], PdfError> =>
    Effect.tryPromise({
        try: () => validatePdfBytes(bytes, { profile, ...(safetyLimits === undefined ? {} : { limits: safetyLimits }) }),
        catch: (error) => PdfError.of({ _tag: 'Preflight', engine: 'page-validation-wasm', detail: formatPageValidationDetail(profile, error) }, 'PdfPreflight.run')(error),
    }).pipe(
        Effect.map((report) =>
            report.failures.map((failure) => makeFinding(failure.ruleId, 'error', failure.category, 'page-validation-wasm', failure.message, Option.match(Option.fromNullishOr(failure.guidance), { onNone: () => undefined, onSome: (guide) => ({ guidance: `${guide.possibleCause} — ${guide.suggestedFix}` }) }))),
        ),
    );

const summarizeFindings = (findings: readonly PreflightFinding[]) =>
    Array.reduce(findings, { errors: 0, warnings: 0, infos: 0 }, (acc, item) =>
        Match.value(item.severity).pipe(
            Match.when('error', () => ({ ...acc, errors: acc.errors + 1 })),
            Match.when('warning', () => ({ ...acc, warnings: acc.warnings + 1 })),
            Match.when('info', () => ({ ...acc, infos: acc.infos + 1 })),
            Match.exhaustive,
        ),
    );

const mapKuraFindings = (engine: 'kura-pdf' | 'kura-pdf-wasm', result: KuraCheckResult): readonly PreflightFinding[] => [
    ...result.issues.map((issue) => makeFinding(issue.code, result.compliant ? 'info' : 'error', 'conformance', engine, issue.detail, { detail: issue.fixed ? 'auto-remediable via PdfSeparation.convert' : 'requires manual remediation' })),
    ...result.analysis.map((entry) => makeFinding(entry.code, 'info', 'metadata', engine, entry.detail)),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfPreflight };
