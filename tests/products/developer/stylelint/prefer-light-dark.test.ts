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
        { description: 'sibling --*-light and --*-dark with non-color values skipped', code: ':root { --gap-light: 8px; --gap-dark: 12px; }' },
        { description: 'sibling --*-light color with non-color --*-dark skipped', code: ':root { --ink-light: #111; --ink-dark: 12px; }' },
        { description: 'unpaired --*-light color without --*-dark sibling skipped', code: ':root { --ink-light: #111; }' },
        { description: 'bare --light and --dark without stem skipped', code: ':root { --light: #111; --dark: #eee; }' },
        { description: 'mismatched stems --bg-light and --fg-dark skipped', code: ':root { --bg-light: #fff; --fg-dark: #000; }' },
        { description: 'non-sibling --*-light and --*-dark across different rules skipped', code: '.a { --ink-light: #111; } .b { --ink-dark: #eee; }' },
        { description: 'multi-token var() in --*-light/--*-dark pair skipped', code: ':root { --border-light: var(--a) var(--b); --border-dark: var(--c); }' },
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
        {
            description: 'sibling --*-light and --*-dark hex color pair inside rule',
            code: ':root { --bg-light: #fff; --bg-dark: #000; }',
            message: `Sibling custom properties "--bg-light" and "--bg-dark" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'sibling --*-light and --*-dark single var() pair at root',
            code: '--ink-light: var(--gray-900); --ink-dark: var(--gray-100);',
            message: `Sibling custom properties "--ink-light" and "--ink-dark" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 30,
        },
        {
            description: 'sibling --*-light and --*-dark oklch() pair when dark precedes light',
            code: '.card { --surface-dark: oklch(0.2 0.02 240); --surface-light: oklch(0.95 0.01 240); }',
            message: `Sibling custom properties "--surface-light" and "--surface-dark" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 46,
            endLine: 1,
            endColumn: 84,
        },
        {
            description: 'sibling --fg-light and --fg-dark color pair flagged',
            code: ':root { --fg-light: #111; --fg-dark: #eee; }',
            message: `Sibling custom properties "--fg-light" and "--fg-dark" can collapse into light-dark(<light>, <dark>) (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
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
