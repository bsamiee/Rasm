import { Array, Effect, Option, Record, Result, Schema, Struct, Tuple } from 'effect';
import type { ValidationErrorKind, ValidationOptions } from 'page-validation-wasm';
import { Finding } from '#/conformance/finding';
import { Kura } from '#/conformance/kura';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAILURES = {
    input_io: { _tag: 'Engine', engine: 'page-validation' },
    parser: { _tag: 'Malformed' },
    safety_limit: { _tag: 'Unsupported', engine: 'page-validation' },
    profile: { _tag: 'Unsupported', engine: 'page-validation' },
    unknown: { _tag: 'Engine', engine: 'page-validation' },
} as const satisfies Record<ValidationErrorKind, PdfError['reason']>;

// --- [MODELS] --------------------------------------------------------------------------

const Rule = Schema.TemplateLiteralParser([Schema.NonEmptyString, ':', Schema.NonEmptyString, ':', Schema.Int]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const validate = Effect.fn('Standards.validate')(function* (bytes: Uint8Array, standard: typeof Standard.Type, options: Pick<ValidationOptions, 'limits'> & Pick<NonNullable<Parameters<Kura['Service']['check']>[2]>, 'password'> = {}) {
    const kura = yield* Kura;
    const subject = yield* Standard.designation(standard);
    const engine = yield* Effect.tryPromise({ try: () => import('page-validation-wasm'), catch: PdfError.of({ _tag: 'Unavailable' }, 'page-validation-wasm') });
    const profile = Array.findFirst(Record.values(engine.ValidationProfile), (value: string) => value === standard);
    const { validation, conformance } = yield* Effect.all(
        {
            validation: profile.pipe(
                Option.map((covered) =>
                    Effect.tryPromise({
                        try: () => engine.validatePdfBytes(bytes, { profile: covered, ...Struct.pick(options, ['limits']) }),
                        catch: (cause) => PdfError.of(cause instanceof engine.PageError ? FAILURES[cause.kind] : FAILURES.unknown, subject)(cause),
                    }),
                ),
                Effect.transposeOption,
            ),
            conformance: Effect.result(kura.check(bytes, Option.some(standard), Struct.pick(options, ['password']))),
        },
        { concurrency: 'unbounded' },
    );
    const checked = yield* Result.match(conformance, {
        onFailure: (error) => (PdfError.fields.reason.guards.Unsupported(error.reason) && Option.isSome(profile) ? Effect.succeedNone : error),
        onSuccess: Effect.succeedSome,
    });
    const verdicts = [
        ...Option.toArray(validation).map((report) => ({
            compliant: report.isCompliant,
            findings: report.failures.map((failure) =>
                Finding.make({
                    code: failure.ruleId,
                    detail: failure.message,
                    severity: 'Error',
                    pages: [],
                    fixed: false,
                    clause: Option.map(Schema.decodeUnknownOption(Rule)(failure.ruleId), Tuple.get(2)),
                    guidance: Option.fromNullOr(failure.guidance),
                    source: 'page-validation',
                }),
            ),
        })),
        ...Option.toArray(checked),
    ];
    return { compliant: verdicts.every((verdict) => verdict.compliant), findings: verdicts.flatMap((verdict) => verdict.findings) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Standards = { validate } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Standards };
