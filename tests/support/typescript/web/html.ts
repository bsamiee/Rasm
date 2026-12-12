import { Cause, Effect } from 'effect';
import { type ConditionalEvent, HtmlValidate, Rule } from 'html-validate';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONDITIONAL = /^(?:if\s|endif$)/iu;

// --- [SERVICES] ------------------------------------------------------------------------

class ConditionalComment extends Rule {
    override setup() {
        this.on('conditional', ({ condition, location }: ConditionalEvent) => {
            if (CONDITIONAL.test(condition)) {
                this.report({ node: null, message: 'Use of conditional comments are deprecated', location });
            }
        });
    }
}

const validator = new HtmlValidate({
    extends: ['html-validate:recommended'],
    plugins: [{ name: '@rasm/testing', rules: { 'rasm/no-conditional-comment': ConditionalComment } }],
    rules: {
        'no-inline-style': 'off',
        'no-conditional-comment': 'off',
        'prefer-native-element': ['error', { exclude: ['radio', 'checkbox'] }],
        'rasm/no-conditional-comment': 'error',
        'valid-id': ['error', { relaxed: true }],
        'id-pattern': ['error', { pattern: /^(?:--|-?[\p{L}_])[\p{L}\p{N}_-]*$/u }],
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertValidHtml = (html: string) =>
    Effect.promise(() => validator.validateString(html)).pipe(
        Effect.filterOrFail(
            ({ valid }) => valid,
            (report) => new Cause.UnknownError(report, `HTML validation failed:\n${report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n')}`),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertValidHtml };
