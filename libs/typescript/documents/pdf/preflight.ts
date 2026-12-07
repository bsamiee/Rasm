import { Boolean, Context, Effect, Layer, Match, Option, Schema } from 'effect';
import { binaryPath, check, type Level } from 'kura-pdf';
import { type SafetyLimitsOptions, validatePdfBytes, ValidationProfile } from 'page-validation-wasm';
import { validatePdfUA, validatePdfX } from 'pdfnative';
import { PdfDocument } from '#/document';
import { PdfError } from '#/error';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type PreflightProfileId = 'print-cmyk' | 'pdfx-1a' | 'pdfx-3' | 'pdfx-4' | 'pdfa-1a' | 'pdfa-1b' | 'pdfa-2a' | 'pdfa-2b' | 'pdfa-2u' | 'pdfa-3b' | 'pdfua-1' | 'custom';
type PreflightSeverity = 'error' | 'warning' | 'info';
type PreflightCategory = 'boxes' | 'bleed' | 'fonts' | 'images' | 'color' | 'transparency' | 'hairlines' | 'conformance' | 'metadata' | 'structure';
type PreflightSource = 'mupdf' | 'pdfnative' | 'page-validation-wasm' | 'kura-pdf';
type KuraEngineChoice = 'auto' | 'native' | 'wasm';
type DocumentInspectionValue = Effect.Success<ReturnType<PdfDocument['Service']['inspect']>>;
type PageGeometryValue = DocumentInspectionValue['pages'][number];
type PageInventoryValue = DocumentInspectionValue['inventories'][number];

interface PreflightRuleSet {
    readonly requireTrimOrArtBox: boolean;
    readonly minBleedPt: Option.Option<number>;
    readonly requireEmbeddedFonts: boolean;
    readonly warnUnsubsettedFonts: boolean;
    readonly minImageDpi: Option.Option<number>;
    readonly minBitmapDpi: Option.Option<number>;
    readonly forbidDeviceRgb: boolean;
    readonly requireOutputIntent: boolean;
    readonly maxSpotColors: Option.Option<number>;
    readonly forbidTransparency: boolean;
    readonly minHairlinePt: Option.Option<number>;
    readonly runPdfNativeX4: boolean;
    readonly runPdfNativeUa: boolean;
    readonly pageValidationProfile: Option.Option<ValidationProfile>;
    readonly kuraLevel: Option.Option<Level>;
}

interface PreflightOptions {
    readonly profile?: PreflightProfileId;
    readonly password?: string;
    readonly kuraEngine?: KuraEngineChoice;
    readonly includeKura?: boolean;
    readonly rules?: Partial<{
        readonly requireTrimOrArtBox: boolean;
        readonly minBleedPt: number;
        readonly requireEmbeddedFonts: boolean;
        readonly warnUnsubsettedFonts: boolean;
        readonly minImageDpi: number;
        readonly minBitmapDpi: number;
        readonly forbidDeviceRgb: boolean;
        readonly requireOutputIntent: boolean;
        readonly maxSpotColors: number;
        readonly forbidTransparency: boolean;
        readonly minHairlinePt: number;
    }>;
    readonly safetyLimits?: Partial<SafetyLimitsOptions>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const THREE_MM_PT = Paper.toPoints(3, 'mm');

const BASE_RULES: PreflightRuleSet = {
    requireTrimOrArtBox: false,
    minBleedPt: Option.none(),
    requireEmbeddedFonts: true,
    warnUnsubsettedFonts: false,
    minImageDpi: Option.none(),
    minBitmapDpi: Option.none(),
    forbidDeviceRgb: false,
    requireOutputIntent: false,
    maxSpotColors: Option.none(),
    forbidTransparency: false,
    minHairlinePt: Option.none(),
    runPdfNativeX4: false,
    runPdfNativeUa: false,
    pageValidationProfile: Option.none(),
    kuraLevel: Option.none(),
};

const PROFILE_PRESETS = {
    'print-cmyk': {
        ...BASE_RULES,
        requireTrimOrArtBox: true,
        minBleedPt: Option.some(THREE_MM_PT),
        warnUnsubsettedFonts: true,
        minImageDpi: Option.some(300),
        minBitmapDpi: Option.some(600),
        forbidDeviceRgb: true,
        requireOutputIntent: true,
        minHairlinePt: Option.some(0.25),
    },
    'pdfx-1a': {
        ...BASE_RULES,
        requireTrimOrArtBox: true,
        minBleedPt: Option.some(THREE_MM_PT),
        minImageDpi: Option.some(300),
        minBitmapDpi: Option.some(600),
        forbidDeviceRgb: true,
        requireOutputIntent: true,
        forbidTransparency: true,
        minHairlinePt: Option.some(0.25),
        kuraLevel: Option.some('x1a'),
    },
    'pdfx-3': {
        ...BASE_RULES,
        requireTrimOrArtBox: true,
        minBleedPt: Option.some(THREE_MM_PT),
        minImageDpi: Option.some(300),
        requireOutputIntent: true,
        forbidTransparency: true,
        minHairlinePt: Option.some(0.25),
        kuraLevel: Option.some('x3'),
    },
    'pdfx-4': {
        ...BASE_RULES,
        requireTrimOrArtBox: true,
        minBleedPt: Option.some(THREE_MM_PT),
        minImageDpi: Option.some(300),
        minBitmapDpi: Option.some(600),
        requireOutputIntent: true,
        minHairlinePt: Option.some(0.25),
        runPdfNativeX4: true,
        kuraLevel: Option.some('x4'),
    },
    'pdfa-1a': {
        ...BASE_RULES,
        forbidTransparency: true,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_1A),
        kuraLevel: Option.some('1a'),
    },
    'pdfa-1b': {
        ...BASE_RULES,
        forbidTransparency: true,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_1B),
        kuraLevel: Option.some('1b'),
    },
    'pdfa-2a': {
        ...BASE_RULES,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_2A),
        kuraLevel: Option.some('2a'),
    },
    'pdfa-2b': {
        ...BASE_RULES,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_2B),
        kuraLevel: Option.some('2b'),
    },
    'pdfa-2u': {
        ...BASE_RULES,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_2U),
        kuraLevel: Option.some('2u'),
    },
    'pdfa-3b': {
        ...BASE_RULES,
        pageValidationProfile: Option.some(ValidationProfile.PDF_A_3B),
        kuraLevel: Option.some('3b'),
    },
    'pdfua-1': {
        ...BASE_RULES,
        runPdfNativeUa: true,
        pageValidationProfile: Option.some(ValidationProfile.PDF_UA_1),
    },
    custom: BASE_RULES,
} as const satisfies Record<PreflightProfileId, PreflightRuleSet>;

// --- [MODELS] --------------------------------------------------------------------------

const Profile = Schema.Literals(['print-cmyk', 'pdfx-1a', 'pdfx-3', 'pdfx-4', 'pdfa-1a', 'pdfa-1b', 'pdfa-2a', 'pdfa-2b', 'pdfa-2u', 'pdfa-3b', 'pdfua-1', 'custom']);
const Severity = Schema.Literals(['error', 'warning', 'info']);
const Category = Schema.Literals(['boxes', 'bleed', 'fonts', 'images', 'color', 'transparency', 'hairlines', 'conformance', 'metadata', 'structure']);
const Source = Schema.Literals(['mupdf', 'pdfnative', 'page-validation-wasm', 'kura-pdf']);
const NonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

class PreflightFinding extends Schema.Opaque<PreflightFinding>()(
    Schema.Struct({
        code: Schema.NonEmptyString,
        severity: Severity,
        category: Category,
        source: Source,
        page: Schema.OptionFromUndefinedOr(NonNegativeInt),
        message: Schema.String,
        guidance: Schema.OptionFromUndefinedOr(Schema.String),
        detail: Schema.OptionFromUndefinedOr(Schema.String),
    }),
) {}

class PreflightSummary extends Schema.Opaque<PreflightSummary>()(
    Schema.Struct({
        errors: NonNegativeInt,
        warnings: NonNegativeInt,
        infos: NonNegativeInt,
        pageCount: NonNegativeInt,
    }),
) {}

class PreflightReport extends Schema.Opaque<PreflightReport>()(
    Schema.Struct({
        profile: Profile,
        passed: Schema.Boolean,
        summary: PreflightSummary,
        engines: Schema.Array(Source),
        findings: Schema.Array(PreflightFinding),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class PdfPreflight extends Context.Service<PdfPreflight>()('@rasm/pdf/preflight/PdfPreflight', {
    make: Effect.gen(function* () {
        const documents = yield* PdfDocument;
        const run = Effect.fn('PdfPreflight.run')(function* (bytes: Uint8Array, options?: PreflightOptions) {
            const profile: PreflightProfileId = options?.profile ?? 'pdfx-4';
            const rules = resolveRuleSet(profile, options?.rules);
            const includeKura = options?.includeKura ?? true;
            const kuraEngine: KuraEngineChoice = options?.kuraEngine ?? 'auto';
            const inspection = yield* documents.inspect(bytes, {
                ...(options?.password === undefined ? {} : { password: options.password }),
                ...Option.match(rules.minHairlinePt, {
                    onNone: () => ({}),
                    onSome: (hairlineThresholdPt) => ({ hairlineThresholdPt }),
                }),
            });
            const mupdfFindings = evaluateInspection(inspection, rules);
            const nativeX4 = yield* Boolean.match(rules.runPdfNativeX4, {
                onFalse: () => Effect.succeed<readonly PreflightFinding[]>([]),
                onTrue: () => runPdfNativeX4Check(bytes),
            });
            const nativeUa = yield* Boolean.match(rules.runPdfNativeUa, {
                onFalse: () => Effect.succeed<readonly PreflightFinding[]>([]),
                onTrue: () => runPdfNativeUaCheck(bytes),
            });
            const wasmFindings = yield* Option.match(rules.pageValidationProfile, {
                onNone: () => Effect.succeed<readonly PreflightFinding[]>([]),
                onSome: (validationProfile) => runPageValidationCheck(bytes, validationProfile, options?.safetyLimits),
            });
            const kuraFindings = yield* Option.match(rules.kuraLevel.pipe(Option.filter(() => includeKura)), {
                onNone: () => Effect.succeed<readonly PreflightFinding[]>([]),
                onSome: (level) => runKuraCheck(bytes, level, kuraEngine, options?.password),
            });
            const findings: readonly PreflightFinding[] = [...mupdfFindings, ...nativeX4, ...nativeUa, ...wasmFindings, ...kuraFindings];
            const engines: readonly PreflightSource[] = [
                'mupdf',
                ...Boolean.match(rules.runPdfNativeX4 || rules.runPdfNativeUa, { onTrue: () => ['pdfnative' as const], onFalse: () => [] }),
                ...Option.match(rules.pageValidationProfile, { onSome: () => ['page-validation-wasm' as const], onNone: () => [] }),
                ...Boolean.match(includeKura && Option.isSome(rules.kuraLevel), { onTrue: () => ['kura-pdf' as const], onFalse: () => [] }),
            ];
            const errors = findings.filter((item) => item.severity === 'error').length;
            const warnings = findings.filter((item) => item.severity === 'warning').length;
            const infos = findings.filter((item) => item.severity === 'info').length;
            return PreflightReport.make({
                profile,
                passed: errors === 0,
                summary: PreflightSummary.make({
                    errors,
                    warnings,
                    infos,
                    pageCount: inspection.metadata.pageCount,
                }),
                engines,
                findings,
            });
        });

        const isCompliant = Effect.fn('PdfPreflight.isCompliant')(function* (bytes: Uint8Array, options?: PreflightOptions) {
            const report = yield* run(bytes, options);
            return report.passed;
        });

        return { run, isCompliant } as const;
    }),
}) {
    // --- [SCHEMAS]

    static readonly Profile = Profile;
    static readonly Severity = Severity;
    static readonly Category = Category;
    static readonly Source = Source;
    static readonly Finding = PreflightFinding;
    static readonly Summary = PreflightSummary;
    static readonly Report = PreflightReport;

    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfPreflight, PdfPreflight.make);
    static readonly live = PdfPreflight.layer.pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveRuleSet = (profile: PreflightProfileId, overrides?: PreflightOptions['rules']): PreflightRuleSet => {
    const preset = PROFILE_PRESETS[profile];
    return {
        ...preset,
        requireTrimOrArtBox: overrides?.requireTrimOrArtBox ?? preset.requireTrimOrArtBox,
        minBleedPt: Option.fromUndefinedOr(overrides?.minBleedPt).pipe(Option.orElse(() => preset.minBleedPt)),
        requireEmbeddedFonts: overrides?.requireEmbeddedFonts ?? preset.requireEmbeddedFonts,
        warnUnsubsettedFonts: overrides?.warnUnsubsettedFonts ?? preset.warnUnsubsettedFonts,
        minImageDpi: Option.fromUndefinedOr(overrides?.minImageDpi).pipe(Option.orElse(() => preset.minImageDpi)),
        minBitmapDpi: Option.fromUndefinedOr(overrides?.minBitmapDpi).pipe(Option.orElse(() => preset.minBitmapDpi)),
        forbidDeviceRgb: overrides?.forbidDeviceRgb ?? preset.forbidDeviceRgb,
        requireOutputIntent: overrides?.requireOutputIntent ?? preset.requireOutputIntent,
        maxSpotColors: Option.fromUndefinedOr(overrides?.maxSpotColors).pipe(Option.orElse(() => preset.maxSpotColors)),
        forbidTransparency: overrides?.forbidTransparency ?? preset.forbidTransparency,
        minHairlinePt: Option.fromUndefinedOr(overrides?.minHairlinePt).pipe(Option.orElse(() => preset.minHairlinePt)),
    };
};

const makeFinding = (input: { readonly code: string; readonly severity: PreflightSeverity; readonly category: PreflightCategory; readonly source: PreflightSource; readonly page?: number; readonly message: string; readonly guidance?: string; readonly detail?: string }): PreflightFinding =>
    PreflightFinding.make({
        code: input.code,
        severity: input.severity,
        category: input.category,
        source: input.source,
        page: Option.fromUndefinedOr(input.page),
        message: input.message,
        guidance: Option.fromUndefinedOr(input.guidance),
        detail: Option.fromUndefinedOr(input.detail),
    });

const checkDocumentMetadata = (inspection: DocumentInspectionValue, rules: PreflightRuleSet): readonly PreflightFinding[] => [
    ...Boolean.match(rules.requireOutputIntent && inspection.metadata.outputIntents.length === 0, {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'MISSING_OUTPUT_INTENT',
                severity: 'error',
                category: 'color',
                source: 'mupdf',
                message: 'Document declares no OutputIntent ICC characterization for press reproduction.',
                guidance: 'Embed a GTS_PDFX OutputIntent with an ICC output profile (e.g. ISO Coated v2 or GRACoL).',
            }),
        ],
    }),
    ...Boolean.match(inspection.metadata.repaired, {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'REPAIRED_XREF',
                severity: 'warning',
                category: 'structure',
                source: 'mupdf',
                message: 'PDF cross-reference table required structural repair on open.',
                guidance: 'Rewrite the PDF cleanly before submitting to print or archival workflows.',
            }),
        ],
    }),
];

const checkPageBoxes = (page: PageGeometryValue, rules: PreflightRuleSet): readonly PreflightFinding[] => {
    const { media, bleed, trim, art } = page.boxes;
    const hasTrimOrArt = Option.isSome(trim) || Option.isSome(art);
    const missingBoxFinding = Boolean.match(rules.requireTrimOrArtBox && !hasTrimOrArt, {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'MISSING_TRIM_OR_ART_BOX',
                severity: 'error',
                category: 'boxes',
                source: 'mupdf',
                page: page.pageIndex,
                message: `Page ${page.pageIndex + 1} lacks both /TrimBox and /ArtBox.`,
                guidance: 'Define an explicit /TrimBox specifying finished page dimensions after cutting.',
            }),
        ],
    });
    const bothTrimAndArtFinding = Boolean.match(Option.isSome(trim) && Option.isSome(art), {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'BOTH_TRIM_AND_ART_BOX',
                severity: 'warning',
                category: 'boxes',
                source: 'mupdf',
                page: page.pageIndex,
                message: `Page ${page.pageIndex + 1} defines both /TrimBox and /ArtBox (PDF/X allows only one).`,
            }),
        ],
    });
    const bleedNestingFinding = Option.match(bleed, {
        onNone: () => [],
        onSome: (bleedRect) =>
            Boolean.match(Paper.rectContains(media, bleedRect), {
                onTrue: () => [],
                onFalse: () => [
                    makeFinding({
                        code: 'BLEED_EXCEEDS_MEDIA',
                        severity: 'error',
                        category: 'boxes',
                        source: 'mupdf',
                        page: page.pageIndex,
                        message: `Page ${page.pageIndex + 1} /BleedBox extends outside /MediaBox.`,
                    }),
                ],
            }),
    });
    const trimNestingFinding = Option.match(trim, {
        onNone: () => [],
        onSome: (trimRect) => {
            const container = Option.getOrElse(bleed, () => media);
            return Boolean.match(Paper.rectContains(container, trimRect), {
                onTrue: () => [],
                onFalse: () => [
                    makeFinding({
                        code: 'TRIM_EXCEEDS_BLEED_OR_MEDIA',
                        severity: 'error',
                        category: 'boxes',
                        source: 'mupdf',
                        page: page.pageIndex,
                        message: `Page ${page.pageIndex + 1} /TrimBox extends outside its enclosing /BleedBox or /MediaBox.`,
                    }),
                ],
            });
        },
    });
    const bleedAdequacyFinding = Option.match(rules.minBleedPt, {
        onNone: () => [],
        onSome: (minBleedPt) =>
            Option.match(trim, {
                onNone: () => [],
                onSome: (trimRect) => {
                    const outer = Option.getOrElse(bleed, () => media);
                    const margins = [trimRect.x0 - outer.x0, trimRect.y0 - outer.y0, outer.x1 - trimRect.x1, outer.y1 - trimRect.y1];
                    const smallest = Math.min(...margins);
                    return Boolean.match(smallest + 0.1 >= minBleedPt, {
                        onTrue: () => [],
                        onFalse: () => [
                            makeFinding({
                                code: 'INSUFFICIENT_BLEED',
                                severity: 'warning',
                                category: 'bleed',
                                source: 'mupdf',
                                page: page.pageIndex,
                                message: `Page ${page.pageIndex + 1} minimum bleed is ${Paper.fromPoints(Math.max(0, smallest), 'mm').toFixed(2)} mm (required ${Paper.fromPoints(minBleedPt, 'mm').toFixed(2)} mm).`,
                                guidance: 'Expand MediaBox/BleedBox outward from TrimBox by at least the required bleed allowance.',
                            }),
                        ],
                    });
                },
            }),
    });
    return [...missingBoxFinding, ...bothTrimAndArtFinding, ...bleedNestingFinding, ...trimNestingFinding, ...bleedAdequacyFinding];
};

const checkPageFonts = (inventory: PageInventoryValue, rules: PreflightRuleSet): readonly PreflightFinding[] =>
    inventory.fonts.flatMap((font) => [
        ...Boolean.match(rules.requireEmbeddedFonts && !font.embedded, {
            onFalse: () => [],
            onTrue: () => [
                makeFinding({
                    code: 'FONT_NOT_EMBEDDED',
                    severity: 'error',
                    category: 'fonts',
                    source: 'mupdf',
                    page: inventory.pageIndex,
                    message: `Page ${inventory.pageIndex + 1} font "${font.baseFont}" (${font.subtype}) is not embedded.`,
                    guidance: 'Embed and subset all fonts before print or archival export.',
                }),
            ],
        }),
        ...Boolean.match(rules.warnUnsubsettedFonts && font.embedded && !font.subset && font.subtype !== 'Type3', {
            onFalse: () => [],
            onTrue: () => [
                makeFinding({
                    code: 'FONT_NOT_SUBSETTED',
                    severity: 'info',
                    category: 'fonts',
                    source: 'mupdf',
                    page: inventory.pageIndex,
                    message: `Page ${inventory.pageIndex + 1} embedded font "${font.baseFont}" is not subsetted.`,
                }),
            ],
        }),
    ]);

const checkPageImages = (inventory: PageInventoryValue, rules: PreflightRuleSet): readonly PreflightFinding[] =>
    inventory.images.flatMap((image) => {
        const minDpi = Math.min(image.effectiveDpiX, image.effectiveDpiY);
        const required = Boolean.match(image.bitsPerComponent === 1 || image.imageMask, {
            onTrue: () => rules.minBitmapDpi.pipe(Option.orElse(() => rules.minImageDpi)),
            onFalse: () => rules.minImageDpi,
        });
        return Option.match(required, {
            onNone: () => [],
            onSome: (threshold) =>
                Boolean.match(minDpi > 0 && minDpi + 1 < threshold, {
                    onFalse: () => [],
                    onTrue: () => [
                        makeFinding({
                            code: 'LOW_IMAGE_RESOLUTION',
                            severity: Boolean.match(minDpi < threshold * 0.5, { onTrue: () => 'error' as const, onFalse: () => 'warning' as const }),
                            category: 'images',
                            source: 'mupdf',
                            page: inventory.pageIndex,
                            message: `Page ${inventory.pageIndex + 1} image (${image.widthPx}x${image.heightPx}px, ${image.colorSpace}) effective resolution is ${Math.round(minDpi)} DPI (minimum ${threshold} DPI).`,
                            guidance: 'Replace with a higher-resolution source image or reduce its placed dimensions.',
                        }),
                    ],
                }),
        });
    });

const checkPageColorAndPaint = (inventory: PageInventoryValue, rules: PreflightRuleSet): readonly PreflightFinding[] => [
    ...Boolean.match(rules.forbidDeviceRgb && inventory.hasDeviceRgb, {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'DEVICE_RGB_DETECTED',
                severity: 'error',
                category: 'color',
                source: 'mupdf',
                page: inventory.pageIndex,
                message: `Page ${inventory.pageIndex + 1} paints RGB color content under a CMYK-only print profile.`,
                guidance: 'Convert RGB objects and images to the target CMYK ICC output profile.',
            }),
        ],
    }),
    ...Option.match(rules.maxSpotColors, {
        onNone: () => [],
        onSome: (limit) =>
            Boolean.match(inventory.spotColors.length > limit, {
                onFalse: () => [],
                onTrue: () => [
                    makeFinding({
                        code: 'SPOT_COLOR_LIMIT_EXCEEDED',
                        severity: 'warning',
                        category: 'color',
                        source: 'mupdf',
                        page: inventory.pageIndex,
                        message: `Page ${inventory.pageIndex + 1} uses ${inventory.spotColors.length} spot color(s) (limit ${limit}): ${inventory.spotColors.join(', ')}.`,
                    }),
                ],
            }),
    }),
    ...Boolean.match(rules.forbidTransparency && (inventory.hasTransparency || inventory.hasSoftMask || inventory.blendModes.length > 0), {
        onFalse: () => [],
        onTrue: () => [
            makeFinding({
                code: 'TRANSPARENCY_FORBIDDEN',
                severity: 'error',
                category: 'transparency',
                source: 'mupdf',
                page: inventory.pageIndex,
                message: `Page ${inventory.pageIndex + 1} contains live transparency or non-normal blend modes (${inventory.blendModes.join(', ') || 'alpha/soft-mask'}).`,
                guidance: 'Flatten transparency or target PDF/X-4 / PDF/A-2 which support live transparency.',
            }),
        ],
    }),
    ...Option.match(rules.minHairlinePt, {
        onNone: () => [],
        onSome: (minPt) =>
            Boolean.match(inventory.hairlines.length > 0, {
                onFalse: () => [],
                onTrue: () => [
                    makeFinding({
                        code: 'HAIRLINE_STROKE_DETECTED',
                        severity: 'warning',
                        category: 'hairlines',
                        source: 'mupdf',
                        page: inventory.pageIndex,
                        message: `Page ${inventory.pageIndex + 1} has ${inventory.hairlines.length} stroke(s) thinner than ${minPt} pt (minimum ${Option.getOrElse(inventory.minStrokePt, () => 0).toFixed(3)} pt).`,
                        guidance: `Thicken hairline strokes to at least ${minPt} pt for reliable plate imaging.`,
                    }),
                ],
            }),
    }),
];

const evaluateInspection = (inspection: DocumentInspectionValue, rules: PreflightRuleSet): readonly PreflightFinding[] => [
    ...checkDocumentMetadata(inspection, rules),
    ...inspection.pages.flatMap((page) => checkPageBoxes(page, rules)),
    ...inspection.inventories.flatMap((inventory) => [...checkPageFonts(inventory, rules), ...checkPageImages(inventory, rules), ...checkPageColorAndPaint(inventory, rules)]),
];

const runPdfNativeX4Check = (bytes: Uint8Array): Effect.Effect<readonly PreflightFinding[], PdfError> =>
    Effect.try({
        try: () => validatePdfX(bytes),
        catch: PdfError.of({ _tag: 'Preflight', engine: 'pdfnative', detail: 'PDF/X-4 structural validation failed' }, 'PdfPreflight.run'),
    }).pipe(
        Effect.map((result) => [
            ...result.errors.map((message) =>
                makeFinding({
                    code: 'PDFX4_STRUCTURAL_ERROR',
                    severity: 'error',
                    category: 'conformance',
                    source: 'pdfnative',
                    message,
                }),
            ),
            ...result.warnings.map((message) =>
                makeFinding({
                    code: 'PDFX4_STRUCTURAL_WARNING',
                    severity: 'warning',
                    category: 'conformance',
                    source: 'pdfnative',
                    message,
                }),
            ),
        ]),
    );

const runPdfNativeUaCheck = (bytes: Uint8Array): Effect.Effect<readonly PreflightFinding[], PdfError> =>
    Effect.try({
        try: () => validatePdfUA(bytes),
        catch: PdfError.of({ _tag: 'Preflight', engine: 'pdfnative', detail: 'PDF/UA structural validation failed' }, 'PdfPreflight.run'),
    }).pipe(
        Effect.map((result) => [
            ...result.errors.map((message) =>
                makeFinding({
                    code: 'PDFUA_STRUCTURAL_ERROR',
                    severity: 'error',
                    category: 'structure',
                    source: 'pdfnative',
                    message,
                }),
            ),
            ...result.warnings.map((message) =>
                makeFinding({
                    code: 'PDFUA_STRUCTURAL_WARNING',
                    severity: 'warning',
                    category: 'structure',
                    source: 'pdfnative',
                    message,
                }),
            ),
        ]),
    );

const runPageValidationCheck = (bytes: Uint8Array, profile: ValidationProfile, safetyLimits?: Partial<SafetyLimitsOptions>): Effect.Effect<readonly PreflightFinding[], PdfError> =>
    Effect.tryPromise({
        try: () =>
            validatePdfBytes(bytes, {
                profile,
                ...(safetyLimits === undefined ? {} : { limits: safetyLimits }),
            }),
        catch: PdfError.of({ _tag: 'Preflight', engine: 'page-validation-wasm', detail: `page-validation-wasm failed for profile ${profile}` }, 'PdfPreflight.run'),
    }).pipe(
        Effect.map((report) =>
            report.failures.map((failure) =>
                makeFinding({
                    code: failure.ruleId,
                    severity: 'error',
                    category: Match.value(failure.category).pipe(
                        Match.when('metadata', () => 'metadata' as const),
                        Match.when('conformance', () => 'conformance' as const),
                        Match.exhaustive,
                    ),
                    source: 'page-validation-wasm',
                    message: failure.message,
                    ...Option.match(Option.fromNullishOr(failure.guidance), {
                        onNone: () => ({}),
                        onSome: (guide) => ({ guidance: `${guide.possibleCause} — ${guide.suggestedFix}` }),
                    }),
                }),
            ),
        ),
    );

const useNativeKura = (choice: KuraEngineChoice): boolean =>
    Match.value(choice).pipe(
        Match.when('native', () => true),
        Match.when('wasm', () => false),
        Match.when('auto', () => binaryPath() !== null),
        Match.exhaustive,
    );

const runKuraCheck = (bytes: Uint8Array, level: Level, choice: KuraEngineChoice, password?: string): Effect.Effect<readonly PreflightFinding[], PdfError> => {
    const checkOptions = { analyze: true, ...(password === undefined ? {} : { password }) };
    const invoke = Boolean.match(useNativeKura(choice), {
        onTrue: () =>
            Effect.tryPromise({
                try: () => check(bytes, level, checkOptions),
                catch: PdfError.of({ _tag: 'Preflight', engine: 'kura-pdf', detail: `kura-pdf check failed for level ${level}` }, 'PdfPreflight.run'),
            }),
        onFalse: () =>
            Effect.tryPromise({
                try: () => import('kura-pdf-wasm').then((wasm) => wasm.check(bytes, level, checkOptions)),
                catch: PdfError.of({ _tag: 'Preflight', engine: 'kura-pdf-wasm', detail: `kura-pdf-wasm check failed for level ${level}` }, 'PdfPreflight.run'),
            }),
    });
    return invoke.pipe(
        Effect.map((result) => [
            ...result.issues.map((issue) =>
                makeFinding({
                    code: issue.code,
                    severity: Boolean.match(result.compliant, { onTrue: () => 'info' as const, onFalse: () => 'error' as const }),
                    category: 'conformance',
                    source: 'kura-pdf',
                    message: issue.detail,
                    detail: Boolean.match(issue.fixed, { onTrue: () => 'auto-remediable via PdfSeparation.convert', onFalse: () => 'requires manual remediation' }),
                }),
            ),
            ...result.analysis.map((entry) =>
                makeFinding({
                    code: entry.code,
                    severity: 'info',
                    category: 'metadata',
                    source: 'kura-pdf',
                    message: entry.detail,
                }),
            ),
        ]),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfPreflight };
