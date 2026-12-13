import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HTML = '@namespace "http://www.w3.org/1999/xhtml";\n';
const OPEN = 'Use ":open" for the equivalent "[open]" state (taraz/prefer-state-pseudo-class)';

// --- [COMPOSITION] ---------------------------------------------------------------------

harness.createTestRule({ ruleName: 'taraz/prefer-state-pseudo-class' })({
    description: 'replaces only equivalent presence selectors',
    config: true,
    accept: [
        { code: `${HTML}input[checked], option[selected], button[disabled], fieldset[disabled] { color: inherit; }` },
        { code: `${HTML}select[open], input[required], :is(dialog, select)[open] { color: inherit; }` },
        { code: 'details[open] { color: inherit; }' },
        { code: `${HTML}*|details[open], |dialog[open], details[OPEN] { color: inherit; }` },
        { code: '@namespace svg url(http://www.w3.org/2000/svg); svg|details[open] { color: inherit; }' },
        { code: '@namespace url(http://www.w3.org/2000/svg); details[open] { color: inherit; }' },
    ],
    reject: [
        {
            code: `${HTML}details[open], dialog[open] { display: block; }`,
            fixed: `${HTML}details:open, dialog:open { display: block; }`,
            warnings: [
                { message: OPEN, line: 2, column: 22, endLine: 2, endColumn: 28 },
                { message: OPEN, line: 2, column: 8, endLine: 2, endColumn: 14 },
            ],
        },
        {
            code: `${HTML}:is(select, textarea)[required] { color: inherit; }`,
            fixed: `${HTML}:is(select, textarea):required { color: inherit; }`,
            message: 'Use ":required" for the equivalent "[required]" state (taraz/prefer-state-pseudo-class)',
            line: 2,
            column: 22,
            endLine: 2,
            endColumn: 32,
        },
        {
            code: '@namespace html "http://www.w3.org/1999/xhtml";\nhtml|details[open] { color: inherit }',
            fixed: '@namespace html "http://www.w3.org/1999/xhtml";\nhtml|details:open { color: inherit }',
            message: OPEN,
            line: 2,
            column: 13,
            endLine: 2,
            endColumn: 19,
        },
        {
            code: `${HTML}${String.raw`details:i\73([/*keep*/open], .active)[open] { color: inherit }`}`,
            fixed: `${HTML}${String.raw`details:i\73(:open/*keep*/, .active):open { color: inherit }`}`,
            warnings: [
                { message: OPEN, line: 2, column: 38, endLine: 2, endColumn: 44 },
                { message: OPEN, line: 2, column: 14, endLine: 2, endColumn: 28 },
            ],
        },
        {
            code: `${HTML}${String.raw`details[op\65 n] { color: inherit }`}`,
            fixed: `${HTML}details:open { color: inherit }`,
            message: OPEN,
            line: 2,
            column: 8,
            endLine: 2,
            endColumn: 17,
        },
        {
            code: `${HTML}details { &:is([open]) { color: inherit } }`,
            fixed: `${HTML}details { &:is(:open) { color: inherit } }`,
            message: OPEN,
            line: 2,
            column: 16,
            endLine: 2,
            endColumn: 22,
        },
    ],
});
