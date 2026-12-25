import { Cause, Effect } from 'effect';
import { HtmlValidate, Rule } from 'html-validate';

// --- [VALUES] --------------------------------------------------------------------------

const CONDITIONAL = /^(?:if\s|endif$)/iv;

// --- [TYPES] ---------------------------------------------------------------------------

class ConditionalComment extends Rule {
    override setup() {
        this.on(
            'conditional',
            ({ condition }) => CONDITIONAL.test(condition),
            ({ location }) => this.report({ node: null, message: 'Use of conditional comments are deprecated', location }),
        );
    }
}

const validator = new HtmlValidate({
    extends: ['html-validate:recommended'],
    plugins: [{ name: 'html-validation', rules: { 'html/no-conditional-comment': ConditionalComment } }],
    rules: {
        'no-inline-style': 'off',
        'void-style': 'off',
        'no-conditional-comment': 'off',
        'prefer-native-element': ['error', { exclude: ['radio', 'checkbox'] }],
        'html/no-conditional-comment': 'error',
        'valid-id': ['error', { relaxed: true }],
        'id-pattern': ['error', { pattern: /^(?:--|-?[\p{L}_])[\p{L}\p{N}\-_]*$/v }],
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateHtml = (html: string) =>
    Effect.promise(() => validator.validateString(html)).pipe(
        Effect.filterOrFail(
            ({ valid }) => valid,
            (report) => new Cause.UnknownError(report, `HTML validation failed:\n${report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n')}`),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { validateHtml };
