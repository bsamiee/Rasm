import { Cause, Effect } from 'effect';
import { HtmlValidate } from 'html-validate';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertValidHtml = (html: string) =>
    Effect.promise(() => new HtmlValidate({ extends: ['html-validate:recommended'], rules: { 'no-inline-style': 'off' } }).validateString(html)).pipe(
        Effect.filterOrFail(
            ({ valid }) => valid,
            (report) => new Cause.UnknownError(report, `HTML validation failed:\n${report.results.flatMap(({ messages }) => messages.map(({ line, column, ruleId, message }) => `${line}:${column} [${ruleId}] ${message}`)).join('\n')}`),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertValidHtml };
