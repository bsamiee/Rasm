import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/prefer-light-dark';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'reports every prefers-color-scheme read and every light and dark custom property pair',
    config: true,
    accept: [
        { description: 'already using light-dark()', code: '.card { color: light-dark(var(--ink-l), var(--ink-d)); }' },
        { description: 'sibling --*-light and --*-dark with non-color values', code: ':root { --gap-light: 8px; --gap-dark: 12px; }' },
        { description: 'sibling --*-light color with non-color --*-dark', code: ':root { --ink-light: #111; --ink-dark: 12px; }' },
        { description: 'unpaired --*-light color without --*-dark sibling', code: ':root { --ink-light: #111; }' },
        { description: 'bare --light and --dark without stem', code: ':root { --light: #111; --dark: #eee; }' },
        { description: 'mismatched stems --bg-light and --fg-dark', code: ':root { --bg-light: #fff; --fg-dark: #000; }' },
        { description: 'non-sibling --*-light and --*-dark across different rules', code: '.a { --ink-light: #111; } .b { --ink-dark: #eee; }' },
        { description: 'multi-token var() in --*-light/--*-dark pair', code: ':root { --border-light: var(--a) var(--b); --border-dark: var(--c); }' },
    ],
    reject: [
        {
            description: 'prefers-color-scheme dark block overriding only colors',
            code: '.card { color: var(--ink-l); background-color: var(--bg-l); } @media (prefers-color-scheme: dark) { .card { color: var(--ink-d); background-color: var(--bg-d); } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 70,
            endLine: 1,
            endColumn: 98,
        },
        {
            description: 'prefers-color-scheme block mixing colors and box-shadow',
            code: '.card { color: black; box-shadow: 0 1px 2px black; } @media (prefers-color-scheme: dark) { .card { color: white; box-shadow: 0 2px 4px black; } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 61,
            endLine: 1,
            endColumn: 89,
        },
        {
            description: 'prefers-color-scheme inside a compound media query',
            code: '.card { color: black; } @media (prefers-color-scheme: dark) and (prefers-contrast: more) { .card { color: white; } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 60,
        },
        {
            description: 'one-sided dark override without counterpart',
            code: '@media (prefers-color-scheme: dark) { .card { color: white; } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 8,
            endLine: 1,
            endColumn: 36,
        },
        {
            description: 'multi-token border-color var() override',
            code: '.card { border-color: var(--a) var(--b); } @media (prefers-color-scheme: dark) { .card { border-color: var(--c) var(--d); } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 51,
            endLine: 1,
            endColumn: 79,
        },
        {
            description: 'case-insensitive PREFERS-COLOR-SCHEME media query',
            code: '.card { color: black; } @media (PREFERS-COLOR-SCHEME: DARK) { .card { color: white; } }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 60,
        },
        {
            description: 'nested light and dark @media blocks inside a rule',
            code: '.card { @media (prefers-color-scheme: light) { color: black; } @media (prefers-color-scheme: dark) { color: white; } }',
            warnings: [
                {
                    message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
                    line: 1,
                    column: 16,
                    endLine: 1,
                    endColumn: 45,
                },
                {
                    message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
                    line: 1,
                    column: 71,
                    endLine: 1,
                    endColumn: 99,
                },
            ],
        },
        {
            description: 'inline Chrome 158 if(media(prefers-color-scheme: dark)) branch',
            code: '.card { color: if(media(prefers-color-scheme: dark): var(--ink-d); else: var(--ink-l)); }',
            message: `"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 52,
        },
        {
            description: 'sibling --*-light and --*-dark hex color pair inside rule',
            code: ':root { --bg-light: #fff; --bg-dark: #000; }',
            message: `"--bg-light" and "--bg-dark" are a light and a dark copy; one "--bg: light-dark(<light>, <dark>)" declaration replaces both (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'sibling --*-light and --*-dark single var() pair at root',
            code: '--ink-light: var(--gray-900); --ink-dark: var(--gray-100);',
            message: `"--ink-light" and "--ink-dark" are a light and a dark copy; one "--ink: light-dark(<light>, <dark>)" declaration replaces both (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 30,
        },
        {
            description: 'sibling --*-light and --*-dark oklch() pair when dark precedes light',
            code: '.card { --surface-dark: oklch(0.2 0.02 240); --surface-light: oklch(0.95 0.01 240); }',
            message: `"--surface-light" and "--surface-dark" are a light and a dark copy; one "--surface: light-dark(<light>, <dark>)" declaration replaces both (${RULE_NAME})`,
            line: 1,
            column: 46,
            endLine: 1,
            endColumn: 84,
        },
        {
            description: 'sibling --fg-light and --fg-dark color pair',
            code: ':root { --fg-light: #111; --fg-dark: #eee; }',
            message: `"--fg-light" and "--fg-dark" are a light and a dark copy; one "--fg: light-dark(<light>, <dark>)" declaration replaces both (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
        },
    ],
});
