import { Cause, Effect } from 'effect';
import { type ConditionalEvent, HtmlValidate, Rule } from 'html-validate';

// --- [SERVICES] ------------------------------------------------------------------------

class ConditionalComment extends Rule {
    override setup() {
        this.on('conditional', ({ condition, location }: ConditionalEvent) => {
            if (/^(?:if\s|endif$)/iu.test(condition)) {
                this.report({ node: null, message: 'Use of conditional comments are deprecated', location });
            }
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertValidHtml = (html: string) =>
    Effect.promise(() =>
        new HtmlValidate({
            extends: ['html-validate:recommended'],
            plugins: [{ name: '@rasm/testing', rules: { 'rasm/no-conditional-comment': ConditionalComment } }],
            rules: {
                'no-inline-style': 'off',
                'no-conditional-comment': 'off',
                'rasm/no-conditional-comment': 'error',
                'valid-id': ['error', { relaxed: true }],
                'id-pattern': ['error', { pattern: /^(?:--|-?[\p{L}_])[\p{L}\p{N}_-]*$/u }],
            },
        }).validateString(html),
    ).pipe(
        Effect.filterOrFail(
            ({ valid }) => valid,
            (report) => new Cause.UnknownError(report, `HTML validation failed:\n${report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n')}`),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertValidHtml };
