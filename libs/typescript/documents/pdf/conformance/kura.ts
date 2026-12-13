import { Array, Context, DateTime, Duration, Effect, Exit, Match, Option, Record, Schema, type Scope } from 'effect';
import type { KuraOptions } from 'kura-pdf-wasm';
import { Finding } from '#/conformance/finding';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = { readonly [K in keyof KuraOptions as Exclude<K, 'embedSource' | 'embedSourceMime' | 'now'>]: Exclude<KuraOptions[K], ArrayBuffer> } & { readonly embedSource?: boolean };
type Run<O extends Options> = (input: Uint8Array, level: Option.Option<Standard | 'none'>, options: Partial<O> & { readonly check?: true }) => Effect.Effect<unknown, PdfError, Scope.Scope>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const REJECTIONS = new Map(
    Record.collect(
        {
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
        } as const satisfies Partial<Record<PdfError['reason']['_tag'], readonly string[]>>,
        (tag, codes) => codes.map((code: string) => [code, tag] as const),
    ).flat(),
);

// --- [MODELS] --------------------------------------------------------------------------

const Entries = Schema.Array(Finding).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Checked = Schema.Struct({ ok: Schema.Literal(true), compliant: Schema.Boolean, issues: Entries, analysis: Entries });
const Converted = Schema.Struct({ ok: Schema.Literal(true), pdf: Schema.Uint8Array, issues: Entries, analysis: Entries });

const Rejected = Schema.Struct({ ok: Schema.Literal(false), errorCode: Schema.NonEmptyString, error: Schema.String, suggestedLevel: Schema.String.pipe(Schema.NullOr, Schema.optionalKey), issues: Entries });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRejected = Schema.decodeUnknownOption(Rejected);
const decodeStandard = Schema.decodeUnknownOption(Standard);
const decodeChecked = Schema.decodeUnknownEffect(Checked);
const decodeConverted = Schema.decodeUnknownEffect(Converted);

const wasm = Effect.tryPromise({ try: () => import('kura-pdf-wasm/engine/kura.js').then(({ default: create }) => create()), catch: PdfError.from({ _tag: 'Unavailable' }, 'kura-pdf-wasm') }).pipe(
    Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
    Effect.map((module): Run<Options> =>
        Effect.fnUntraced(function* (input, level, { convertObjects, embedSource, ...options }) {
            const engine = yield* module;
            const now = yield* DateTime.now;
            return yield* Effect.try({
                try: () =>
                    engine.convert(
                        input,
                        Option.getOrElse(level, () => ''),
                        {
                            ...options,
                            ...Record.getSomes({ convertObjects: Option.map(Option.fromUndefinedOr(convertObjects), (objects) => (Array.isArray(objects) ? objects.join(',') : objects)) }),
                            now: `D:${DateTime.formatIso(now).replaceAll(/[-:T]|\.\d+/gu, '')}`,
                            ...(embedSource === true ? { embedSource: input } : {}),
                        },
                    ),
                catch: PdfError.from({ _tag: 'Engine', engine: 'kura' }, 'document'),
            });
        }),
    ),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Kura extends Context.Service<Kura>()('@rasm/pdf/conformance/kura', {
    make: <O extends Options = Options>(run?: Run<O>) =>
        Effect.map(run === undefined ? wasm : Effect.succeed(run), (execute) => {
            const settle = <A>(accept: (raw: unknown) => Effect.Effect<A, Schema.SchemaError>) =>
                Effect.fnUntraced(function* (bytes: Uint8Array, target: Option.Option<Standard>, options: Partial<O> & { readonly check?: true }) {
                    const subject = Option.match(target, { onNone: () => 'document', onSome: Standard.designation });
                    const raw = yield* execute(
                        bytes,
                        Option.orElse(target, () => (options.profile === undefined ? Option.some('none' as const) : Option.none())),
                        options,
                    );
                    return yield* Option.match(decodeRejected(raw), {
                        onNone: () => accept(raw).pipe(Effect.mapError(PdfError.from({ _tag: 'Engine', engine: 'kura' }, subject))),
                        onSome: (rejected) =>
                            Effect.fail(
                                PdfError.of(
                                    Match.value(REJECTIONS.get(rejected.errorCode) ?? 'Engine').pipe(
                                        Match.withReturnType<PdfError['reason']>(),
                                        Match.when('PasswordRequired', () => ({ _tag: options.password === undefined ? 'PasswordRequired' : 'PasswordRejected' })),
                                        Match.when('Nonconforming', (_tag) => ({ _tag, engine: 'kura', ...Record.getSomes({ suggested: Option.flatMap(Option.fromNullishOr(rejected.suggestedLevel), decodeStandard) }) })),
                                        Match.whenOr('Unsupported', 'Engine', (_tag) => ({ _tag, engine: 'kura' })),
                                        Match.orElse((_tag) => ({ _tag })),
                                    ),
                                    subject,
                                    rejected,
                                ),
                            ),
                    });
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
            } as const;
        }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
