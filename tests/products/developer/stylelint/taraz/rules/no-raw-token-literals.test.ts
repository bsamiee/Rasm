import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-raw-token-literals', {
    setting: [true, { types: ['string'] }],
    accept: { 'var() reference without a string fallback': '@layer components { .label { --title: var(--title-token); } }' },
    reject: { 'quoted string fallback inside var()': { code: '@layer components { .label { --title: var(--title-token, «"Unavailable"»); } }', messages: /""Unavailable"" in custom property "--title"/v } },
});

testRule('no-raw-token-literals', {
    setting: [true, { ignoreColorSyntaxes: [] }],
    accept: {
        'oklch inside sub-layer @layer tokens.color': '@layer tokens.color { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }',
        'relative color deriving from var()': '@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); } }',
        'color-mix over token and transparent': '@layer components { .card { --tint: color-mix(in oklab, var(--accent) 50%, transparent); } }',
        'light-dark over tokens': '@layer components { .card { --fg: light-dark(var(--ink-l), var(--ink-d)); } }',
        'non-color hash identifier': '@layer components { .card { --anchor: #section-1; } }',
        'system color and keyword easing': '@layer components { .card { --fg: CanvasText; --ease: ease-out; } }',
        '@property initial-value registration': '@property --accent { syntax: "<color>"; inherits: false; initial-value: oklch(50% 0.1 200deg); }',
    },
    reject: {
        'raw oklch outside @layer tokens': { code: '@layer components { .card { --accent: «oklch(67.75% 0.1815 288.2deg)»; } }', messages: /"oklch\(67\.75% 0\.1815 288\.2deg\)" in custom property "--accent"/v },
        'nested @layer tokens inside a non-token layer': { code: '@layer components { @layer tokens { .card { --accent: «oklch(50% 0.1 200deg)»; } } }' },
        'raw cubic-bezier outside @layer tokens': { code: '@layer components { .card { --ease: «cubic-bezier(0.2, 0, 0, 1)»; } }' },
        'raw hex inside color-mix()': { code: '@layer components { .card { --tint: color-mix(in oklab, «#ffffff» 50%, transparent); } }' },
        'raw origin color inside relative color': { code: '@layer components { .card { --tint: oklch(from «#ffffff» l c h / 0.5); } }' },
        'raw color inside var() fallback': { code: '@layer components { .card { --tint: var(--accent, «oklch(50% 0.1 200deg)»); } }' },
        'raw color inside if() branch': { code: '@layer components { .card { --tint: if(style(--dark: 1): «oklch(20% 0.02 260deg)»; else: var(--surface)); } }' },
        'raw color inside typed attr() fallback': { code: '.card{--tint:attr(data-tint type(<color>),«oklch(50% 0.1 200deg)»);}' },
    },
});

testRule('no-raw-token-literals', {
    setting: [true, { allowRelativeColors: false }],
    accept: { 'custom function with an argument starting with from': '.card{--v:--custom(from var(--v));}' },
    reject: { 'relative color over var() when allowRelativeColors is false': { code: '@layer components { .card { --tint: «oklch(from var(--accent) l c h / 0.5)»; } }' } },
});

testRule('no-raw-token-literals', {
    setting: [true, { ignoreColorSyntaxes: ['hex', 'named'] }],
    accept: { 'hex delegated to color-no-hex': '@layer components { .card { --tint: #ffffff; } }', 'named color delegated to color-named': '@layer components { .card { --tint: rebeccapurple; } }', 'environment name matching a color keyword': '.card { --tint: env(red, var(--accent)); }' },
});

testRule('no-raw-token-literals', { reject: { 'hex and named colors when native color rules are off': { code: '.card{--fg:«#abc»;--bg:«red»;}', messages: [/"#abc" in custom property "--fg"/v, /"red" in custom property "--bg"/v] } } });

testRule('no-raw-token-literals', { rules: { 'color-no-hex': true, 'color-named': 'never' }, reject: { 'escaped named color missed by native color-named': { code: String.raw`.card{--fg:«r\65 d»;--bg:#abc;}` } } });
