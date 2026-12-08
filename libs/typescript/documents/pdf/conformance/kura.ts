import { Array, Context, Duration, Effect, Exit, Layer, Match, Option, Predicate, Record, Schema, type Scope } from 'effect';
import type { convert } from 'kura-pdf';
import type { KuraOptions } from 'kura-pdf-wasm';
import { Finding } from '#/conformance/finding';
import { PdfError } from '#/errors';
import { Standard } from '#/standard';

// --- [TYPES] ---------------------------------------------------------------------------

type Declared = Omit<KuraOptions, 'embedSource' | 'embedSourceMime'> & Pick<NonNullable<Parameters<typeof convert>[2]>, 'embedSource' | 'imageMaxPpi' | 'ocr' | 'ocrEngine' | 'fontFolder'>;

type Options = { readonly [K in keyof Declared]: Exclude<Declared[K], ArrayBuffer> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const REJECTIONS = {
    Malformed: ['PARSE_ERROR', 'NESTING_TOO_DEEP'],
    Missing: ['ICC_PROFILE_MISSING'],
    Unavailable: ['CONVERT_TIMEOUT'],
    PasswordRequired: ['PASSWORD_REQUIRED'],
    Unsupported: ['BAD_LEVEL', 'RASTERIZER_UNAVAILABLE', 'ENCRYPTED_ADEPT', 'ENCRYPTED_UNSUPPORTED'],
    Nonconforming: [
        'LEVEL_VERIFY_ONLY',
        'UA_UNSUPPORTED_LEVEL',
        'TRANSPARENCY_P1',
        'JBIG2_NOT_ALLOWED',
        'JPX_UNREADABLE',
        'CMYK_MIXED_P1',
        'RGB_UNDER_CMYK_P1',
        'X1A_COLOR_UNCONVERTIBLE',
        'FACTURX_REQUIRES_PDFA3',
        'FONT_FORMAT_NOT_ALLOWED',
        'FONT_UNEMBEDDABLE',
        'IMAGE_DEPTH_UNSUPPORTED',
        'EMBED_SOURCE_UNSUPPORTED_LEVEL',
        'NOT_PDFA',
    ],
} as const satisfies Partial<Record<PdfError['reason']['_tag'], readonly string[]>>;

// --- [MODELS] --------------------------------------------------------------------------

const Entries = Schema.Array(Finding).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Checked = Schema.Struct({ ok: Schema.Literal(true), compliant: Schema.Boolean, issues: Entries, analysis: Entries });
const Converted = Schema.Struct({ ok: Schema.Literal(true), pdf: Schema.Uint8Array, issues: Entries, analysis: Entries });

class Rejected extends Schema.Opaque<Rejected>()(Schema.Struct({ ok: Schema.Literal(false), errorCode: Schema.NonEmptyString, error: Schema.String, suggestedLevel: Schema.String.pipe(Schema.NullOr, Schema.optionalKey), issues: Entries })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Kura extends Context.Service<
    Kura,
    {
        readonly convert: (bytes: Uint8Array, target: Option.Option<typeof Standard.Type>, options?: Options) => Effect.Effect<{ readonly pdf: Uint8Array; readonly findings: readonly Finding[] }, PdfError>;
        readonly check: (bytes: Uint8Array, target: Option.Option<typeof Standard.Type>, options?: Options) => Effect.Effect<{ readonly compliant: boolean; readonly findings: readonly Finding[] }, PdfError>;
    }
>()('@rasm/pdf/conformance/kura') {
    // --- [CONSTRUCTORS]

    static readonly make = (run: (input: Uint8Array, level: Option.Option<typeof Standard.Type | 'none'>, options: Options & { readonly check?: true }) => Effect.Effect<unknown, PdfError, Scope.Scope>): Kura['Service'] => {
        const settle =
            <S extends typeof Checked | typeof Converted>(accepted: S) =>
            (bytes: Uint8Array, target: Option.Option<typeof Standard.Type>, options: Options & { readonly check?: true }) => {
                const subject = Option.match(target, { onNone: () => 'document', onSome: Standard.designation });
                return run(
                    bytes,
                    Option.orElse(target, () => (options.profile === undefined ? Option.some('none' as const) : Option.none())),
                    options,
                ).pipe(
                    Effect.flatMap((raw) => Option.match(Schema.decodeUnknownOption(Rejected)(raw), { onNone: () => Effect.succeed(raw), onSome: (rejected) => PdfError.of(Kura.#reason(rejected, options), subject)(rejected) })),
                    Effect.flatMap((raw) => Schema.decodeUnknownEffect(accepted)(raw).pipe(Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'kura' }, subject)))),
                    Effect.scoped,
                );
            };
        return Kura.of({
            convert: Effect.fn('Kura.convert')(function* (bytes: Uint8Array, target: Option.Option<typeof Standard.Type>, options: Options = {}) {
                const { pdf, issues, analysis } = yield* settle(Converted)(bytes, target, options);
                return { pdf, findings: [...issues, ...analysis] };
            }),
            check: Effect.fn('Kura.check')(function* (bytes: Uint8Array, target: Option.Option<typeof Standard.Type>, options: Options = {}) {
                const { compliant, issues, analysis } = yield* settle(Checked)(bytes, target, { ...options, check: true });
                return { compliant, findings: [...issues, ...analysis] };
            }),
        });
    };

    static readonly layerWasm = Layer.effect(
        Kura,
        Effect.tryPromise({ try: () => import('kura-pdf-wasm/engine/kura.js'), catch: PdfError.of({ _tag: 'Unavailable' }, 'kura-pdf-wasm') }).pipe(
            Effect.flatMap((engine) => Effect.tryPromise({ try: () => engine.default(), catch: PdfError.of({ _tag: 'Unavailable' }, 'kura-pdf-wasm') })),
            Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
            Effect.map((module) =>
                Kura.make((input, level, { embedSource, ...options }) => {
                    const settings: Record.ReadonlyRecord<string, unknown> = options;
                    return Effect.flatMap(module, (engine) =>
                        Effect.try({
                            try: () =>
                                engine.convert(
                                    input,
                                    Option.getOrElse(level, () => ''),
                                    { ...Record.map(settings, (value) => (Array.isArray(value) ? Array.join(value.filter(Predicate.isString), ',') : value)), ...(embedSource === true ? { embedSource: input } : {}) },
                                ),
                            catch: PdfError.of({ _tag: 'Engine', engine: 'kura' }, 'kura-pdf-wasm'),
                        }),
                    );
                }),
            ),
        ),
    );

    // --- [DECODING]

    static readonly #reason = ({ errorCode, suggestedLevel }: Rejected, { password }: Options): PdfError['reason'] =>
        Match.value(
            Record.findFirst(REJECTIONS, (codes: readonly string[]) => codes.includes(errorCode)).pipe(
                Option.map(([tag]) => tag),
                Option.getOrElse(() => 'Engine' as const),
            ),
        ).pipe(
            Match.withReturnType<PdfError['reason']>(),
            Match.when('PasswordRequired', () => ({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' })),
            Match.when('Nonconforming', (_tag) => ({ _tag, engine: 'kura', ...Record.getSomes({ suggested: Option.flatMap(Option.fromNullishOr(suggestedLevel), Schema.decodeUnknownOption(Standard)) }) })),
            Match.whenOr('Unsupported', 'Engine', (_tag) => ({ _tag, engine: 'kura' })),
            Match.orElse((_tag) => ({ _tag })),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
