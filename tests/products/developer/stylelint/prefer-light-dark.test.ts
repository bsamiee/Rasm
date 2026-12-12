import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/prefer-light-dark';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { mode: 'block-only' }] }, { config: [true, { mode: 'any' }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { mode: 'strict' }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'flags pure color prefers-color-scheme blocks and inline if(media()) branches',
    config: true,
    accept: [
        { description: 'mixed block with box-shadow skipped in block-only mode', code: '.card { color: black; box-shadow: 0 1px 2px black; } @media (prefers-color-scheme: dark) { .card { color: white; box-shadow: 0 2px 4px black; } }' },
        { description: 'compound media query skipped', code: '.card { color: black; } @media (prefers-color-scheme: dark) and (prefers-contrast: more) { .card { color: white; } }' },
        { description: 'one-sided dark override without counterpart', code: '@media (prefers-color-scheme: dark) { .card { color: white; } }' },
        { description: 'already using light-dark()', code: '.card { color: light-dark(var(--ink-l), var(--ink-d)); }' },
        { description: 'multi-token border-color var() pair cannot collapse into one light-dark()', code: '.card { border-color: var(--a) var(--b); } @media (prefers-color-scheme: dark) { .card { border-color: var(--c) var(--d); } }' },
    ],
    reject: [
        {
            description: 'standalone prefers-color-scheme dark block overriding only colors',
            code: '.card { color: var(--ink-l); background-color: var(--bg-l); } @media (prefers-color-scheme: dark) { .card { color: var(--ink-d); background-color: var(--bg-d); } }',
            message: `Pure color overrides inside "@media (prefers-color-scheme: dark)" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 63,
            endLine: 1,
            endColumn: 164,
        },
        {
            description: 'case-insensitive PREFERS-COLOR-SCHEME media query',
            code: '.card { color: black; } @media (PREFERS-COLOR-SCHEME: DARK) { .card { color: white; } }',
            message: `Pure color overrides inside "@media (prefers-color-scheme: dark)" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 25,
            endLine: 1,
            endColumn: 88,
        },
        {
            description: 'nested light and dark @media blocks inside a rule detect each other as counterparts',
            code: '.card { @media (prefers-color-scheme: light) { color: black; } @media (prefers-color-scheme: dark) { color: white; } }',
            warnings: [
                {
                    message: `Pure color overrides inside "@media (prefers-color-scheme: light)" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
                    line: 1,
                    column: 9,
                    endLine: 1,
                    endColumn: 63,
                },
                {
                    message: `Pure color overrides inside "@media (prefers-color-scheme: dark)" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
                    line: 1,
                    column: 64,
                    endLine: 1,
                    endColumn: 117,
                },
            ],
        },
        {
            description: 'inline Chrome 158 if(media(prefers-color-scheme: dark)) color branch',
            code: '.card { color: if(media(prefers-color-scheme: dark): var(--ink-d); else: var(--ink-l)); }',
            message: `Inline if(media(prefers-color-scheme: ...)) color branch on "color" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 16,
            endLine: 1,
            endColumn: 87,
        },
    ],
});

testRule({
    description: 'flags individual collapsible color declarations inside mixed blocks in any mode',
    config: [true, { mode: 'any' }],
    reject: [
        {
            description: 'flags color declaration while ignoring box-shadow in mixed dark block',
            code: '.card { color: black; box-shadow: 0 1px 2px black; } @media (prefers-color-scheme: dark) { .card { color: white; box-shadow: 0 2px 4px black; } }',
            message: `Pure color overrides inside "@media (prefers-color-scheme: dark)" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 100,
            endLine: 1,
            endColumn: 113,
        },
    ],
});
