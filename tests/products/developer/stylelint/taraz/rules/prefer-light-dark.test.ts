import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-light-dark', {
    accept: {
        'system preference drives layout': '@media (prefers-color-scheme: dark) { .card { display: none; } }',
        'system preference chooses an imported sheet': '@import "dark.css" (prefers-color-scheme: dark);',
        'system preference supplies a guarded fallback': '@supports not (color: light-dark(black, white)) { @media (prefers-color-scheme: dark) { .card { color: white; } } }',
        'untyped variables are not necessarily color tokens': ':root { --gap-light: var(--small); --gap-dark: var(--large); }',
        'the combined name already has a separate meaning': ':root { --ink: black; --ink-light: #111; --ink-dark: #eee; }',
        'border stroke variables can contain one-dimensional images': '.card { border-color: var(--a) var(--b); } @media (prefers-color-scheme: dark) { .card { border-color: var(--c) var(--d); } }',
        'falling back to a preceding declaration': ':root { --ink-light: black; --ink-light: oklch(30% 0 0); --ink-dark: #eee; }',
        'sibling --*-light and --*-dark with non-color values': ':root { --gap-light: 8px; --gap-dark: 12px; }',
        'sibling --*-light color with non-color --*-dark': ':root { --ink-light: #111; --ink-dark: 12px; }',
        'bare --light and --dark without stem': ':root { --light: #111; --dark: #eee; }',
        'non-sibling --*-light and --*-dark across different rules': '.a { --ink-light: #111; } .b { --ink-dark: #eee; }',
        'multi-token var() in --*-light/--*-dark pair': ':root { --border-light: var(--a) var(--b); --border-dark: var(--c); }',
    },
    reject: {
        'prefers-color-scheme dark block overriding only colors': {
            code: '.card { color: var(--ink-l); background-color: var(--bg-l); } @media «(prefers-color-scheme: dark)» { .card { color: var(--ink-d); background-color: var(--bg-d); } }',
            text: '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"',
        },
        'prefers-color-scheme block mixing colors and box-shadow': { code: '.card { color: black; box-shadow: 0 1px 2px black; } @media «(prefers-color-scheme: dark)» { .card { color: white; box-shadow: 0 2px 4px black; } }' },
        'prefers-color-scheme inside a compound media query': { code: '.card { color: black; } @media «(prefers-color-scheme: dark)» and (prefers-contrast: more) { .card { color: white; } }' },
        'one-sided dark override without counterpart': { code: '@media «(prefers-color-scheme: dark)» { .card { color: white; } }' },
        'case-insensitive PREFERS-COLOR-SCHEME media query': { code: '.card { color: black; } @media «(PREFERS-COLOR-SCHEME: DARK)» { .card { color: white; } }' },
        'nested light and dark @media blocks inside a rule': {
            code: '.card { @media «(prefers-color-scheme: light)» { color: black; } @media «(prefers-color-scheme: dark)» { color: white; } }',
            text: ['"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"', '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"'],
        },
        'inline Chrome 158 if(media(prefers-color-scheme: dark)) branch': { code: '.card { color: if(media«(prefers-color-scheme: dark)»: var(--ink-d); else: var(--ink-l)); }' },
        'paired adaptive images': { code: ':root { «--hero-light: url(light.png);» --hero-dark: url(dark.png); }', text: 'Combine "--hero-light" and "--hero-dark" through "--hero: light-dark(<light>, <dark>)"' },
        'sibling --*-light and --*-dark oklch() pair when dark precedes light': { code: '.card { --surface-dark: oklch(0.2 0.02 240); «--surface-light: oklch(0.95 0.01 240);» }' },
    },
});
