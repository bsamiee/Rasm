import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('prefer-light-dark', {
    accept: {
        'prefers-color-scheme driving non-color layout properties': '@media (prefers-color-scheme: dark) { .card { display: none; } }',
        'prefers-color-scheme on an @import statement': '@import "dark.css" (prefers-color-scheme: dark);',
        'prefers-color-scheme inside @supports not light-dark() fallback': '@supports not (color: light-dark(black, white)) { @media (prefers-color-scheme: dark) { .card { color: white; } } }',
        'untyped var() values in --*-light and --*-dark pair': ':root { --gap-light: var(--small); --gap-dark: var(--large); }',
        'pair whose combined stem property is already declared': ':root { --ink: black; --ink-light: #111; --ink-dark: #eee; }',
        'multi-token border-color variables under prefers-color-scheme': '.card { border-color: var(--a) var(--b); } @media (prefers-color-scheme: dark) { .card { border-color: var(--c) var(--d); } }',
        'duplicate --*-light declaration providing a fallback': ':root { --ink-light: black; --ink-light: oklch(30% 0 0); --ink-dark: #eee; }',
        'non-color values in --*-light and --*-dark pair': ':root { --gap-light: 8px; --gap-dark: 12px; }',
        'mismatched color and length values in --*-light and --*-dark pair': ':root { --ink-light: #111; --ink-dark: 12px; }',
        'bare --light and --dark properties without a shared stem': ':root { --light: #111; --dark: #eee; }',
        '--*-light and --*-dark declared in separate rules': '.a { --ink-light: #111; } .b { --ink-dark: #eee; }',
        'multi-token var() list in --*-light and --*-dark pair': ':root { --border-light: var(--a) var(--b); --border-dark: var(--c); }',
    },
    reject: {
        'prefers-color-scheme dark block overriding only colors': { code: '.card { color: var(--ink-l); background-color: var(--bg-l); } @media «(prefers-color-scheme: dark)» { .card { color: var(--ink-d); background-color: var(--bg-d); } }', messages: /prefers-color-scheme/v },
        'prefers-color-scheme block mixing colors and box-shadow': { code: '.card { color: black; box-shadow: 0 1px 2px black; } @media «(prefers-color-scheme: dark)» { .card { color: white; box-shadow: 0 2px 4px black; } }' },
        'prefers-color-scheme inside a compound media query': { code: '.card { color: black; } @media «(prefers-color-scheme: dark)» and (prefers-contrast: more) { .card { color: white; } }' },
        'one-sided prefers-color-scheme override without a base color rule': { code: '@media «(prefers-color-scheme: dark)» { .card { color: white; } }' },
        'uppercase prefers-color-scheme media query': { code: '.card { color: black; } @media «(PREFERS-COLOR-SCHEME: DARK)» { .card { color: white; } }' },
        'nested light and dark @media blocks inside one rule': { code: '.card { @media «(prefers-color-scheme: light)» { color: black; } @media «(prefers-color-scheme: dark)» { color: white; } }', messages: [/prefers-color-scheme/v, /prefers-color-scheme/v] },
        'inline if(media(prefers-color-scheme: dark)) branch': { code: '.card { color: if(media«(prefers-color-scheme: dark)»: var(--ink-d); else: var(--ink-l)); }' },
        'paired --*-light and --*-dark image tokens': { code: ':root { «--hero-light: url(light.png);» --hero-dark: url(dark.png); }', messages: /"--hero: light-dark\(<light>, <dark>\)"/v },
        'paired --*-dark and --*-light oklch() tokens when dark precedes light': { code: '.card { --surface-dark: oklch(0.2 0.02 240); «--surface-light: oklch(0.95 0.01 240);» }', messages: /"--surface: light-dark\(<light>, <dark>\)"/v },
    },
});
