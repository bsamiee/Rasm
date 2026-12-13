import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/prefer-light-dark';
const SCHEME = `"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme" (${RULE_NAME})`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const pair = (stem: string): string => `Combine "${stem}-light" and "${stem}-dark" through "${stem}: light-dark(<light>, <dark>)" (${RULE_NAME})`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'recognizes adaptive colors and images independently of system-only media',
    config: true,
    accept: [
        { description: 'system preference drives layout', code: '@media (prefers-color-scheme: dark) { .card { display: none; } }' },
        { description: 'system preference chooses an imported sheet', code: '@import "dark.css" (prefers-color-scheme: dark);' },
        { description: 'system preference supplies a guarded fallback', code: '@supports not (color: light-dark(black, white)) { @media (prefers-color-scheme: dark) { .card { color: white; } } }' },
        { description: 'untyped variables are not necessarily color tokens', code: ':root { --gap-light: var(--small); --gap-dark: var(--large); }' },
        { description: 'the combined name already has a separate meaning', code: ':root { --ink: black; --ink-light: #111; --ink-dark: #eee; }' },
        { description: 'falling back to a preceding declaration', code: ':root { --ink-light: black; --ink-light: oklch(30% 0 0); --ink-dark: #eee; }' },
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
            message: SCHEME,
            line: 1,
            column: 70,
            endLine: 1,
            endColumn: 98,
        },
        {
            description: 'prefers-color-scheme block mixing colors and box-shadow',
            code: '.card { color: black; box-shadow: 0 1px 2px black; } @media (prefers-color-scheme: dark) { .card { color: white; box-shadow: 0 2px 4px black; } }',
            message: SCHEME,
            line: 1,
            column: 61,
            endLine: 1,
            endColumn: 89,
        },
        {
            description: 'prefers-color-scheme inside a compound media query',
            code: '.card { color: black; } @media (prefers-color-scheme: dark) and (prefers-contrast: more) { .card { color: white; } }',
            message: SCHEME,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 60,
        },
        {
            description: 'one-sided dark override without counterpart',
            code: '@media (prefers-color-scheme: dark) { .card { color: white; } }',
            message: SCHEME,
            line: 1,
            column: 8,
            endLine: 1,
            endColumn: 36,
        },
        {
            description: 'multi-token border-color var() override',
            code: '.card { border-color: var(--a) var(--b); } @media (prefers-color-scheme: dark) { .card { border-color: var(--c) var(--d); } }',
            message: SCHEME,
            line: 1,
            column: 51,
            endLine: 1,
            endColumn: 79,
        },
        {
            description: 'case-insensitive PREFERS-COLOR-SCHEME media query',
            code: '.card { color: black; } @media (PREFERS-COLOR-SCHEME: DARK) { .card { color: white; } }',
            message: SCHEME,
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
                    message: SCHEME,
                    line: 1,
                    column: 16,
                    endLine: 1,
                    endColumn: 45,
                },
                {
                    message: SCHEME,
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
            message: SCHEME,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 52,
        },
        {
            description: 'paired adaptive images',
            code: ':root { --hero-light: url(light.png); --hero-dark: url(dark.png); }',
            message: pair('--hero'),
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 38,
        },
        {
            description: 'sibling --*-light and --*-dark hex color pair inside rule',
            code: ':root { --bg-light: #fff; --bg-dark: #000; }',
            message: pair('--bg'),
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'sibling --*-light and --*-dark oklch() pair when dark precedes light',
            code: '.card { --surface-dark: oklch(0.2 0.02 240); --surface-light: oklch(0.95 0.01 240); }',
            message: pair('--surface'),
            line: 1,
            column: 46,
            endLine: 1,
            endColumn: 84,
        },
        {
            description: 'sibling --fg-light and --fg-dark color pair',
            code: ':root { --fg-light: #111; --fg-dark: #eee; }',
            message: pair('--fg'),
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 26,
        },
    ],
});
