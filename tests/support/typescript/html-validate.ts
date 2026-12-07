import { Effect, ErrorReporter, Match, Schema } from 'effect';
import { type ConfigData, HtmlValidate, type Report } from 'html-validate';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_CONFIG: ConfigData = {
    extends: ['html-validate:recommended'],
    rules: {
        'no-inline-style': 'off',
    },
};

// --- [ERRORS] --------------------------------------------------------------------------

const HtmlValidationReason = Schema.TaggedUnion({
    Execution: {},
    Invalid: { report: Schema.Unknown },
    Matchers: {},
});

class HtmlValidationError extends Schema.TaggedError<HtmlValidationError, { readonly brand: unique symbol }>()('HtmlValidationError', {
    reason: HtmlValidationReason,
    message: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
}) {
    override get [ErrorReporter.severity]() {
        return Match.valueTags(this.reason, {
            Execution: () => 'Error' as const,
            Invalid: () => 'Warn' as const,
            Matchers: () => 'Error' as const,
        });
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatReport = (report: Report): string => report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n');

const validate = (html: string, config?: ConfigData): Effect.Effect<Report, HtmlValidationError> =>
    Effect.tryPromise({
        try: () => new HtmlValidate(config === undefined ? DEFAULT_CONFIG : { ...DEFAULT_CONFIG, ...config, rules: { ...DEFAULT_CONFIG.rules, ...config.rules } }).validateString(html),
        catch: (cause) => HtmlValidationError.make({ reason: { _tag: 'Execution' }, message: 'html-validate execution failed', cause }),
    });

const assertValid = (html: string, config?: ConfigData): Effect.Effect<Report, HtmlValidationError> =>
    Effect.filterOrFail(
        validate(html, config),
        ({ valid }) => valid,
        (report) => HtmlValidationError.make({ reason: { _tag: 'Invalid', report }, message: `HTML validation failed:\n${formatReport(report)}` }),
    );

const registerMatchers: Effect.Effect<void, HtmlValidationError> = Effect.tryPromise({
    try: () => import('html-validate/vitest'),
    catch: (cause) => HtmlValidationError.make({ reason: { _tag: 'Matchers' }, message: 'html-validate/vitest matcher registration failed', cause }),
}).pipe(Effect.asVoid);

// --- [COMPOSITION] ---------------------------------------------------------------------

const HtmlValidation = { Error: HtmlValidationError, defaultConfig: DEFAULT_CONFIG, formatReport, validate, assertValid, registerMatchers } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HtmlValidation };
