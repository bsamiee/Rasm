import { Cause, Effect } from 'effect';
import { type ConfigData, HtmlValidate, type Report } from 'html-validate';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_CONFIG: ConfigData = {
    extends: ['html-validate:recommended'],
    rules: {
        'no-inline-style': 'off',
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatReport = (report: Report): string => report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n');

const validate = (html: string, config?: ConfigData): Effect.Effect<Report, Cause.UnknownError> =>
    Effect.tryPromise({
        try: () => new HtmlValidate(config === undefined ? DEFAULT_CONFIG : { ...DEFAULT_CONFIG, ...config, rules: { ...DEFAULT_CONFIG.rules, ...config.rules } }).validateString(html),
        catch: (cause) => new Cause.UnknownError(cause, 'html-validate execution failed'),
    });

const assertValid = (html: string, config?: ConfigData): Effect.Effect<Report, Cause.UnknownError> =>
    Effect.filterOrFail(
        validate(html, config),
        ({ valid }) => valid,
        (report) => new Cause.UnknownError(report, `HTML validation failed:\n${formatReport(report)}`),
    );

const registerMatchers: Effect.Effect<void, Cause.UnknownError> = Effect.tryPromise({
    try: () => import('html-validate/vitest'),
    catch: (cause) => new Cause.UnknownError(cause, 'html-validate/vitest matcher registration failed'),
}).pipe(Effect.asVoid);

// --- [COMPOSITION] ---------------------------------------------------------------------

const HtmlValidation = { defaultConfig: DEFAULT_CONFIG, formatReport, validate, assertValid, registerMatchers } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HtmlValidation };
