import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-raw-token-literals', {
    setting: [true, { types: ['string'] }],
    accept: {
        'an unconfigured reference': '@layer components { .label { --title: var(--title-token); } }',
    },
    reject: {
        'reports the quoted fallback at its own source range': { code: '@layer components { .label { --title: var(--title-token, «"Unavailable"»); } }', text: 'Unexpected raw token literal ""Unavailable"" in custom property "--title" outside token layers' },
    },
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
        '@property initial-value exemption': '@property --accent { syntax: "<color>"; inherits: false; initial-value: oklch(50% 0.1 200deg); }',
    },
    reject: {
        'raw oklch outside @layer tokens': { code: '@layer components { .card { --accent: «oklch(67.75% 0.1815 288.2deg)»; } }', text: 'Unexpected raw token literal "oklch(67.75% 0.1815 288.2deg)" in custom property "--accent" outside token layers' },
        'nested @layer components { @layer tokens {} } is NOT top-level tokens': { code: '@layer components { @layer tokens { .card { --accent: «oklch(50% 0.1 200deg)»; } } }' },
        'raw cubic-bezier outside @layer tokens': { code: '@layer components { .card { --ease: «cubic-bezier(0.2, 0, 0, 1)»; } }' },
        'raw hex smuggled inside color-mix': { code: '@layer components { .card { --tint: color-mix(in oklab, «#ffffff» 50%, transparent); } }' },
        'raw origin literal inside relative color': { code: '@layer components { .card { --tint: oklch(from «#ffffff» l c h / 0.5); } }' },
        'raw color smuggled inside var() fallback': { code: '@layer components { .card { --tint: var(--accent, «oklch(50% 0.1 200deg)»); } }' },
        'raw color smuggled inside if() branch': { code: '@layer components { .card { --tint: if(style(--dark: 1): «oklch(20% 0.02 260deg)»; else: var(--surface)); } }' },
        'typed attribute fallback containing a raw color': { code: '.card{--tint:attr(data-tint type(<color>),«oklch(50% 0.1 200deg)»);}' },
    },
});

testRule('no-raw-token-literals', {
    setting: [true, { allowRelativeColors: false }],
    accept: {
        'custom function with an argument named from': '.card{--v:--custom(from var(--v));}',
    },
    reject: {
        'rejects relative color over var() when allowRelativeColors is false': { code: '@layer components { .card { --tint: «oklch(from var(--accent) l c h / 0.5)»; } }' },
    },
});

testRule('no-raw-token-literals', {
    setting: [true, { ignoreColorSyntaxes: ['hex', 'named'] }],
    accept: {
        'hex ignored when delegated to color-no-hex': '@layer components { .card { --tint: #ffffff; } }',
        'named color ignored when delegated to color-named': '@layer components { .card { --tint: rebeccapurple; } }',
        'environment names are not color values': '.card { --tint: env(red, var(--accent)); }',
    },
    reject: {},
});

testRule('no-raw-token-literals', {
    reject: {
        'hex and named colors when the native rules are off': { code: '.card{--fg:«#abc»;--bg:«red»;}', text: ['Unexpected raw token literal "#abc" in custom property "--fg" outside token layers', 'Unexpected raw token literal "red" in custom property "--bg" outside token layers'] },
    },
});

testRule('no-raw-token-literals', {
    rules: { 'color-no-hex': true, 'color-named': 'never' },
    reject: {
        'an escaped name the native rule misses': { code: String.raw`.card{--fg:«r\65 d»;--bg:#abc;}` },
    },
});
