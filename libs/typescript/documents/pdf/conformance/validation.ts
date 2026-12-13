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

// --- [COMPOSITION] ---------------------------------------------------------------------

const decodeRule = Schema.decodeUnknownOption(Rule);

const Validation = {
    validate: Effect.fn('Validation.validate')(function* (bytes: Uint8Array, standard: Standard, options: Pick<ValidationOptions, 'limits'> & Pick<NonNullable<Parameters<Kura['Service']['check']>[2]>, 'password'> = {}) {
        const kura = yield* Kura;
        const subject = Standard.designation(standard);
        const engine = yield* Effect.tryPromise({ try: () => import('page-validation-wasm'), catch: PdfError.from({ _tag: 'Unavailable' }, 'page-validation-wasm') });
        const profile = Array.findFirst(Record.values(engine.ValidationProfile), (value: string) => value === standard);
        const { validation, conformance } = yield* Effect.all(
            {
                validation: profile.pipe(
                    Option.map((covered) =>
                        Effect.tryPromise({
                            try: () => engine.validatePdfBytes(bytes, { profile: covered, ...Struct.pick(options, ['limits']) }),
                            catch: (cause) => PdfError.of(cause instanceof engine.PageError ? FAILURES[cause.kind] : FAILURES.unknown, subject, cause),
                        }),
                    ),
                    Effect.transposeOption,
                ),
                conformance: Effect.result(kura.check(bytes, Option.some(standard), Struct.pick(options, ['password']))).pipe(
                    Effect.flatMap(
                        Result.match({
                            onFailure: (error) => (error.reason._tag === 'Unsupported' && Option.isSome(profile) ? Effect.succeedNone : Effect.fail(error)),
                            onSuccess: Effect.succeedSome,
                        }),
                    ),
                ),
            },
            { concurrency: 'unbounded' },
        );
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
                        clause: Option.map(decodeRule(failure.ruleId), Tuple.get(2)),
                        guidance: Option.fromNullOr(failure.guidance),
                        source: 'page-validation',
                    }),
                ),
            })),
            ...Option.toArray(conformance),
        ];
        return { compliant: verdicts.every((verdict) => verdict.compliant), findings: verdicts.flatMap((verdict) => verdict.findings) };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Validation };
