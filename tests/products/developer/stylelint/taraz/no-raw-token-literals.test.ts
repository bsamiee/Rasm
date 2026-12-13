import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/no-raw-token-literals';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'checks configured string tokens in substitution fallbacks',
    config: [true, { types: ['string'] }],
    accept: [{ code: '@layer components { .label { --title: var(--title-token); } }' }],
    reject: [
        {
            description: 'reports the quoted fallback at its own source range',
            code: '@layer components { .label { --title: var(--title-token, "Unavailable"); } }',
            message: `Unexpected raw token literal ""Unavailable"" in custom property "--title" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 58,
            endLine: 1,
            endColumn: 71,
        },
    ],
});

testRule({
    description: 'rejects raw color and easing literals outside @layer tokens while permitting algebraic derivations',
    config: [true, { ignoreColorSyntaxes: [] }],
    accept: [
        { description: 'oklch inside @layer tokens', code: '@layer tokens { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }' },
        { description: 'oklch inside sub-layer @layer tokens.color', code: '@layer tokens.color { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }' },
        { description: 'relative color deriving from var()', code: '@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); } }' },
        { description: 'color-mix over token and transparent', code: '@layer components { .card { --tint: color-mix(in oklab, var(--accent) 50%, transparent); } }' },
        { description: 'light-dark over tokens', code: '@layer components { .card { --fg: light-dark(var(--ink-l), var(--ink-d)); } }' },
        { description: 'non-color hash identifier', code: '@layer components { .card { --anchor: #section-1; } }' },
        { description: 'system color and keyword easing', code: '@layer components { .card { --fg: CanvasText; --ease: ease-out; } }' },
        { description: '@property initial-value exemption', code: '@property --accent { syntax: "<color>"; inherits: false; initial-value: oklch(50% 0.1 200deg); }' },
    ],
    reject: [
        {
            description: 'raw oklch outside @layer tokens',
            code: '@layer components { .card { --accent: oklch(67.75% 0.1815 288.2deg); } }',
            message: `Unexpected raw token literal "oklch(67.75% 0.1815 288.2deg)" in custom property "--accent" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 39,
            endLine: 1,
            endColumn: 68,
        },
        {
            description: 'nested @layer components { @layer tokens {} } is NOT top-level tokens',
            code: '@layer components { @layer tokens { .card { --accent: oklch(50% 0.1 200deg); } } }',
            message: `Unexpected raw token literal "oklch(50% 0.1 200deg)" in custom property "--accent" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 55,
            endLine: 1,
            endColumn: 76,
        },
        {
            description: 'raw cubic-bezier outside @layer tokens',
            code: '@layer components { .card { --ease: cubic-bezier(0.2, 0, 0, 1); } }',
            message: `Unexpected raw token literal "cubic-bezier(0.2, 0, 0, 1)" in custom property "--ease" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 37,
            endLine: 1,
            endColumn: 63,
        },
        {
            description: 'raw hex smuggled inside color-mix',
            code: '@layer components { .card { --tint: color-mix(in oklab, #ffffff 50%, transparent); } }',
            message: `Unexpected raw token literal "#ffffff" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 57,
            endLine: 1,
            endColumn: 64,
        },
        {
            description: 'raw named color outside @layer tokens',
            code: '@layer components { .card { --tint: rebeccapurple; } }',
            message: `Unexpected raw token literal "rebeccapurple" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 37,
            endLine: 1,
            endColumn: 50,
        },
        {
            description: 'raw origin literal inside relative color',
            code: '@layer components { .card { --tint: oklch(from #ffffff l c h / 0.5); } }',
            message: `Unexpected raw token literal "#ffffff" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 48,
            endLine: 1,
            endColumn: 55,
        },
        {
            description: 'raw color smuggled inside var() fallback',
            code: '@layer components { .card { --tint: var(--accent, oklch(50% 0.1 200deg)); } }',
            message: `Unexpected raw token literal "oklch(50% 0.1 200deg)" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 51,
            endLine: 1,
            endColumn: 72,
        },
        {
            description: 'raw color smuggled inside if() branch',
            code: '@layer components { .card { --tint: if(style(--dark: 1): oklch(20% 0.02 260deg); else: var(--surface)); } }',
            message: `Unexpected raw token literal "oklch(20% 0.02 260deg)" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 58,
            endLine: 1,
            endColumn: 80,
        },
        {
            description: 'typed attribute fallback containing a raw color',
            code: '.card{--tint:attr(data-tint type(<color>),oklch(50% 0.1 200deg));}',
            message: `Unexpected raw token literal "oklch(50% 0.1 200deg)" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 43,
            endLine: 1,
            endColumn: 64,
        },
    ],
});

testRule({
    description: 'respects allowRelativeColors: false',
    config: [true, { allowRelativeColors: false }],
    accept: [{ description: 'custom function with an argument named from', code: '.card{--v:--custom(from var(--v));}' }],
    reject: [
        {
            description: 'rejects relative color over var() when allowRelativeColors is false',
            code: '@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); } }',
            message: `Unexpected raw token literal "oklch(from var(--accent) l c h / 0.5)" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 37,
            endLine: 1,
            endColumn: 74,
        },
    ],
});

testRule({
    description: 'respects ignoreColorSyntaxes to prevent double-reporting with color-no-hex and color-named',
    config: [true, { ignoreColorSyntaxes: ['hex', 'named'] }],
    accept: [
        { description: 'hex ignored when delegated to color-no-hex', code: '@layer components { .card { --tint: #ffffff; } }' },
        { description: 'named color ignored when delegated to color-named', code: '@layer components { .card { --tint: rebeccapurple; } }' },
        { description: 'environment names are not color values', code: '.card { --tint: env(red, var(--accent)); }' },
    ],
    reject: [
        {
            description: 'oklch still rejected',
            code: '@layer components { .card { --tint: oklch(50% 0.1 200deg); } }',
            message: `Unexpected raw token literal "oklch(50% 0.1 200deg)" in custom property "--tint" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 37,
            endLine: 1,
            endColumn: 58,
        },
    ],
});

testRule({
    description: 'reports hex and named colors when loaded independently',
    config: true,
    reject: [
        {
            code: '.card{--fg:#abc;--bg:red;}',
            warnings: [
                { message: `Unexpected raw token literal "#abc" in custom property "--fg" outside token layers (${RULE_NAME})`, line: 1, column: 12, endLine: 1, endColumn: 16 },
                { message: `Unexpected raw token literal "red" in custom property "--bg" outside token layers (${RULE_NAME})`, line: 1, column: 22, endLine: 1, endColumn: 25 },
            ],
        },
    ],
});

testRule({
    description: 'delegates ordinary spellings and retains escaped colors the native rules miss',
    config: true,
    extraRules: { 'color-no-hex': true, 'color-named': 'never' },
    warningsFrom: [RULE_NAME],
    reject: [
        {
            code: String.raw`.card{--fg:r\65 d;--bg:#abc;}`,
            message: String.raw`Unexpected raw token literal "r\65 d" in custom property "--fg" outside token layers (${RULE_NAME})`,
            line: 1,
            column: 12,
            endLine: 1,
            endColumn: 18,
        },
    ],
});
