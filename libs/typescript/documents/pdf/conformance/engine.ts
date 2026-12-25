import { Array, Context, DateTime, Duration, Effect, Exit, Match, Option, Record, Schema, type Scope } from 'effect';
import type { KuraOptions } from 'kura-pdf-wasm';
import { Finding } from '#/conformance/finding';
import { Standard } from '#/conformance/standard';
import { PdfObject } from '#/engines/pdf-object';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const REJECTIONS = new Map<string, 'Malformed' | 'Missing' | 'Unavailable' | 'PasswordRequired' | 'Unsupported' | 'Nonconforming'>(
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
        } as const,
        (tag, codes) => codes.map((code) => [code, tag] as const),
    ).flat(),
);

// --- [TYPES] ---------------------------------------------------------------------------

type Job = {
    readonly level: Option.Option<Standard | 'none'>;
    readonly options: { readonly [K in keyof KuraOptions as Exclude<K, 'embedSource' | 'embedSourceMime' | 'now' | 'profile' | 'vars'>]: Exclude<KuraOptions[K], ArrayBuffer> } & {
        readonly embedSource?: boolean;
        readonly native?: { readonly fontFolder?: string; readonly imageMaxPpi?: number; readonly ocr?: boolean; readonly ocrEngine?: string };
    };
    readonly check: boolean;
    readonly profile?: string;
    readonly vars?: Readonly<Record<string, string>>;
};

const Entries = Schema.Array(Finding).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));

const Rejection = Schema.Struct({ ok: Schema.Literal(false), errorCode: Schema.NonEmptyString, error: Schema.String, suggestedLevel: Schema.String.pipe(Schema.NullOr, Schema.optionalKey) });

const Accepted = Schema.Struct({ ok: Schema.Literal(true), compliant: Schema.optionalKey(Schema.Boolean), pdf: Schema.optionalKey(Schema.Uint8Array), issues: Entries, analysis: Entries });

class ConformanceEngine extends Context.Reference<(input: Uint8Array, job: Job) => Effect.Effect<unknown, PdfError, Scope.Scope>>('@rasm/pdf/conformance/engine/ConformanceEngine', { defaultValue: () => wasm }) {
    static readonly run = Effect.fnUntraced(function* (input: Uint8Array, job: Job) {
        const execute = yield* ConformanceEngine;
        const subject = Option.match(Option.filter(job.level, isStandard), { onNone: () => 'document', onSome: Standard.designation });
        const raw = yield* execute(input, job);
        return yield* Option.match(decodeRejected(raw), {
            onNone: () => decodeAccepted(raw).pipe(Effect.mapBoth({ onFailure: PdfError.from({ _tag: 'Engine', engine: 'kura' }, subject), onSuccess: ({ issues, analysis, ...outcome }) => ({ ...outcome, findings: [...issues, ...analysis] }) })),
            onSome: (rejected) => Effect.fail(PdfError.of(reason(rejected, job.options.password), subject, rejected)),
        });
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeDate = Schema.encodeSync(PdfObject.Date);
const isStandard = Schema.is(Standard);
const decodeStandard = Schema.decodeUnknownOption(Standard);
const decodeRejected = Schema.decodeUnknownOption(Rejection);
const decodeAccepted = Schema.decodeUnknownEffect(Accepted);

const reason = ({ errorCode, suggestedLevel }: typeof Rejection.Type, password: string | undefined): PdfError['reason'] =>
    Match.value(REJECTIONS.get(errorCode) ?? 'Engine').pipe(
        Match.withReturnType<PdfError['reason']>(),
        Match.when('PasswordRequired', () => ({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' })),
        Match.when('Nonconforming', (_tag) => ({ _tag, engine: 'kura', ...Record.getSomes({ suggested: decodeStandard(suggestedLevel) }) })),
        Match.whenOr('Unsupported', 'Engine', (_tag) => ({ _tag, engine: 'kura' })),
        Match.orElse((_tag) => ({ _tag })),
    );

const module = Effect.runSync(Effect.tryPromise({ try: () => import('kura-pdf-wasm/engine/kura.js').then(({ default: create }) => create()), catch: PdfError.from({ _tag: 'Unavailable' }, 'kura-pdf-wasm') }).pipe(Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero))));

const wasm = Effect.fnUntraced(function* (input: Uint8Array, { level, options: { convertObjects, embedSource = false, native, ...options }, check, profile, vars }: Job) {
    yield* native === undefined ? Effect.void : PdfError.of({ _tag: 'Unsupported', engine: 'kura' }, 'native engine options');
    const engine = yield* module;
    const now = encodeDate(yield* DateTime.now);
    const given = {
        ...options,
        ...Record.getSomes<string, unknown>({ profile: Option.fromUndefinedOr(profile), vars: Option.fromUndefinedOr(vars), convertObjects: Option.map(Option.fromUndefinedOr(convertObjects), (objects) => Array.ensure(objects).join(',')) }),
        ...(embedSource && { embedSource: input }),
        ...(check && { check }),
        now,
    };
    return yield* Effect.try({
        try: () =>
            engine.convert(
                input,
                Option.getOrElse(level, () => ''),
                given,
            ),
        catch: PdfError.from({ _tag: 'Engine', engine: 'kura' }, 'document'),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConformanceEngine };
