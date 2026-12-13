import { Array, Context, DateTime, Duration, Effect, Exit, Layer, Match, Option, Predicate, Record, Schema, type Scope } from 'effect';
import type { KuraOptions } from 'kura-pdf-wasm';
import { Finding } from '#/conformance/finding';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Declared = Omit<KuraOptions, 'embedSource' | 'embedSourceMime' | 'now'> & { readonly embedSource?: boolean };

type Options = { readonly [K in keyof Declared]: Exclude<Declared[K], ArrayBuffer> };

type Engine<O extends Options> = {
    readonly convert: (bytes: Uint8Array, target: Option.Option<Standard>, options?: O) => Effect.Effect<{ readonly pdf: Uint8Array; readonly findings: readonly Finding[] }, PdfError>;
    readonly check: (bytes: Uint8Array, target: Option.Option<Standard>, options?: O) => Effect.Effect<{ readonly compliant: boolean; readonly findings: readonly Finding[] }, PdfError>;
};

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

const decodeRejected = Schema.decodeUnknownOption(Rejected);
const decodeStandard = Schema.decodeUnknownOption(Standard);
const decodeChecked = Schema.decodeUnknownEffect(Checked);
const decodeConverted = Schema.decodeUnknownEffect(Converted);

class Kura extends Context.Service<Kura, Engine<Options>>()('@rasm/pdf/conformance/kura') {
    // --- [CONSTRUCTORS]

    static readonly make = <O extends Options>(run: (input: Uint8Array, level: Option.Option<Standard | 'none'>, options: Partial<O> & { readonly check?: true }) => Effect.Effect<unknown, PdfError, Scope.Scope>): Engine<O> => {
        const settle = <A>(accept: (raw: unknown) => Effect.Effect<A, Schema.SchemaError>) =>
            Effect.fnUntraced(function* (bytes: Uint8Array, target: Option.Option<Standard>, options: Partial<O> & { readonly check?: true }) {
                const subject = Option.match(target, { onNone: () => 'document', onSome: Standard.designation });
                const raw = yield* run(
                    bytes,
                    Option.orElse(target, () => (options.profile === undefined ? Option.some('none' as const) : Option.none())),
                    options,
                );
                yield* decodeRejected(raw).pipe(
                    Option.map((rejected) => Effect.fail(PdfError.of(Kura.#reason(rejected, options.password), subject, rejected))),
                    Effect.transposeOption,
                );
                return yield* accept(raw).pipe(Effect.mapError(PdfError.from({ _tag: 'Engine', engine: 'kura' }, subject)));
            }, Effect.scoped);
        const convert = settle(decodeConverted);
        const check = settle(decodeChecked);
        return {
            convert: Effect.fn('Kura.convert')(function* (bytes: Uint8Array, target: Option.Option<Standard>, options: Partial<O> = {}) {
                const { pdf, issues, analysis } = yield* convert(bytes, target, options);
                return { pdf, findings: [...issues, ...analysis] };
            }),
            check: Effect.fn('Kura.check')(function* (bytes: Uint8Array, target: Option.Option<Standard>, options: Partial<O> = {}) {
                const { compliant, issues, analysis } = yield* check(bytes, target, { ...options, check: true });
                return { compliant, findings: [...issues, ...analysis] };
            }),
        };
    };

    // --- [DECODING]

    static readonly #reason = ({ errorCode, suggestedLevel }: Rejected, password: Options['password']): PdfError['reason'] =>
        Match.value(
            Record.findFirst(REJECTIONS, (codes: readonly string[]) => codes.includes(errorCode)).pipe(
                Option.map(([tag]) => tag),
                Option.getOrElse(() => 'Engine' as const),
            ),
        ).pipe(
            Match.withReturnType<PdfError['reason']>(),
            Match.when('PasswordRequired', () => ({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' })),
            Match.when('Nonconforming', (_tag) => ({ _tag, engine: 'kura', ...Record.getSomes({ suggested: Option.flatMap(Option.fromNullishOr(suggestedLevel), decodeStandard) }) })),
            Match.whenOr('Unsupported', 'Engine', (_tag) => ({ _tag, engine: 'kura' })),
            Match.orElse((_tag) => ({ _tag })),
        );
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerWasm = Layer.effect(
    Kura,
    Effect.tryPromise({ try: () => import('kura-pdf-wasm/engine/kura.js'), catch: PdfError.from({ _tag: 'Unavailable' }, 'kura-pdf-wasm') }).pipe(
        Effect.flatMap((engine) => Effect.tryPromise({ try: () => engine.default(), catch: PdfError.from({ _tag: 'Unavailable' }, 'kura-pdf-wasm') })),
        Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        Effect.map((module) =>
            Kura.make<Options>(
                Effect.fnUntraced(function* (input, level, { embedSource, ...options }) {
                    const engine = yield* module;
                    const now = yield* DateTime.now;
                    const settings: Record.ReadonlyRecord<string, unknown> = options;
                    return yield* Effect.try({
                        try: () =>
                            engine.convert(
                                input,
                                Option.getOrElse(level, () => ''),
                                {
                                    ...Record.map(settings, (value) => (Array.isArray(value) ? Array.join(value.filter(Predicate.isString), ',') : value)),
                                    now: `D:${DateTime.formatIso(now).replaceAll(/[-:T]|\.\d+/gu, '')}`,
                                    ...(embedSource === true ? { embedSource: input } : {}),
                                },
                            ),
                        catch: PdfError.from({ _tag: 'Engine', engine: 'kura' }, 'document'),
                    });
                }),
            ),
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura, layerWasm };
