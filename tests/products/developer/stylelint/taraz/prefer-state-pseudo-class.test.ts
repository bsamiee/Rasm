import { harness } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

harness.createTestRule({ ruleName: 'taraz/prefer-state-pseudo-class' })({
    description: 'replaces only equivalent presence selectors',
    config: true,
    accept: [
        { code: 'input[checked], option[selected], button[disabled], fieldset[disabled] { color: inherit; }' },
        { code: 'select[open], input[required], :is(dialog, select)[open] { color: inherit; }' },
        { code: '@namespace svg url(http://www.w3.org/2000/svg); svg|details[open] { color: inherit; }' },
        { code: '@namespace url(http://www.w3.org/2000/svg); details[open] { color: inherit; }' },
    ],
    reject: [
        {
            code: 'details[open], dialog[open] { display: block; }',
            fixed: 'details:open, dialog:open { display: block; }',
            warnings: [
                { message: 'Unexpected "[open]"; ":open" states the element state (taraz/prefer-state-pseudo-class)', line: 1, column: 22, endLine: 1, endColumn: 28 },
                { message: 'Unexpected "[open]"; ":open" states the element state (taraz/prefer-state-pseudo-class)', line: 1, column: 8, endLine: 1, endColumn: 14 },
            ],
        },
        {
            code: ':is(select, textarea)[required] { color: inherit; }',
            fixed: ':is(select, textarea):required { color: inherit; }',
            message: 'Unexpected "[required]"; ":required" states the element state (taraz/prefer-state-pseudo-class)',
            line: 1,
            column: 22,
            endLine: 1,
            endColumn: 32,
        },
    ],
});
