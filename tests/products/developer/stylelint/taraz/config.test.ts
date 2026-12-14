import { fileURLToPath } from 'node:url';
import stylelint, { type Config } from 'stylelint';
import taraz from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PROPERTY = /--[a-z]+/u;
const WORKSPACE_CONFIG = fileURLToPath(new URL('../../../../../.config/stylelint.config.ts', import.meta.url));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rulesOf = async (code: string, config: Config) => {
    const { results } = await stylelint.lint({ code, config });
    return results.flatMap(({ warnings }) => warnings.map(({ rule }) => rule)).toSorted();
};

const inWorkspace = async (code: string, fix = false) => {
    const { code: output, results } = await stylelint.lint({ code, configFile: WORKSPACE_CONFIG, fix });
    return { output: output ?? code, rules: results.flatMap(({ warnings, invalidOptionWarnings }) => [...warnings.map(({ rule }) => rule), ...invalidOptionWarnings.map(({ text }) => text)]) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz config', () => {
    it.for([
        { description: 'a false primary setting', rule: 'taraz/grid-minmax', setting: false, detail: 'false' },
        { description: 'a scalar secondary setting', rule: 'taraz/grid-minmax', setting: [true, 'bad-options'], detail: 'bad-options' },
        { description: 'a value outside an option', rule: 'taraz/grid-minmax', setting: [true, { axes: ['diagonal'] }], detail: 'diagonal' },
        { description: 'a malformed pattern', rule: 'taraz/grid-minmax', setting: [true, { ignoreSelectors: ['/[unclosed/'] }], detail: '/[unclosed/' },
        { description: 'an option name every object inherits', rule: 'taraz/grid-minmax', setting: [true, { constructor: true }], detail: 'constructor' },
        { description: 'a threshold every condition reaches', rule: 'taraz/no-repeated-if-expression', setting: [true, { threshold: 1 }], detail: 'threshold' },
    ])('refuses $description', async ({ rule, setting, detail }) => {
        const { results } = await stylelint.lint({ code: '.panel { grid-template-columns: 1fr; }', config: { plugins: [...taraz.plugins], rules: { [rule]: setting } } });

        expect(results.map(({ invalidOptionWarnings, warnings }) => ({ invalid: invalidOptionWarnings.map(({ text }) => text), warnings }))).toStrictEqual([{ invalid: [expect.stringContaining(detail)], warnings: [] }]);
    });

    it('reports with the severity a setting names', async () => {
        const { results } = await stylelint.lint({ code: '@layer a { .panel { grid-template-columns: 1fr; } }', config: { extends: [taraz], rules: { 'taraz/grid-minmax': [true, { severity: 'warning' }] } } });

        expect(results[0]?.warnings).toMatchObject([{ rule: 'taraz/grid-minmax', severity: 'warning' }]);
    });

    it.for([
        { description: 'one report for each raw color', code: '@layer a { .card { --hex: #ffffff; --named: rebeccapurple; --oklch: oklch(50% 0.1 200deg); } }', rules: ['color-named', 'color-no-hex', 'taraz/no-raw-token-literals'] },
        { description: 'one report for an invalid registration', code: '@property --gap { syntax: "<length> <percentage>"; inherits: false; initial-value: 0px; }', rules: ['syntax-string-no-invalid'] },
        {
            description: 'colors in curly arguments, which native rules skip',
            code: '@function --pass(--arg) { result: var(--arg); } @layer a { .card { --fg: --pass({red}); --bg: --pass({#abc}); } }',
            rules: ['taraz/no-raw-token-literals', 'taraz/no-raw-token-literals'],
        },
    ])('gives $description', async ({ code, rules }) => {
        await expect(rulesOf(code, { extends: [taraz] })).resolves.toStrictEqual(rules);
    });

    it.for([
        {
            description: 'valid custom functions',
            code: '@function --step(--n <number>, --pct <percentage>) returns <length> {\n    result: calc(var(--n) * 0.5rem);\n}\n\n@layer a {\n    .card {\n        padding: --step(2, 50%);\n    }\n}',
            rules: [],
        },
        {
            description: 'an invalid prelude and value',
            code: '@function --tint(--base <color> --pct <percentage>) returns <color> {\n    result: var(--base);\n}\n\n@layer a {\n    .card {\n        width: bogus-value;\n    }\n}',
            rules: ['at-rule-prelude-no-invalid', 'declaration-property-value-no-unknown'],
        },
    ])('extends the syntax of native rules to $description', async ({ code, rules }) => {
        await expect(rulesOf(code, { extends: ['stylelint-config-standard', taraz] })).resolves.toStrictEqual(rules);
    });

    it('counts style() queries as reads of a custom property', async () => {
        const { results } = await stylelint.lint({
            code: `@layer tokens { :root { --mode: compact; --tone: dark; --used: 2; --compact: 1; --ignored: 3; --unused: 1rem; } }
                @layer a {
                    .card { padding: if(style(--mode: --compact): 0.5rem; style(--mode: var(--used) --ignored): 0.75rem; else: 1rem); }
                    @container style(--tone: dark) { .card { color: currentcolor; } }
                }`,
            config: { extends: ['@projectwallace/stylelint-plugin/configs/correctness', taraz] },
        });

        expect(results[0]?.warnings.map(({ rule, text }) => `${rule} ${String(CUSTOM_PROPERTY.exec(text)?.[0])}`).toSorted()).toStrictEqual(['--compact', '--ignored', '--unused'].map((name) => `projectwallace/no-unused-custom-properties ${name}`));
    });
});

describe('workspace Stylelint configuration', () => {
    it.for([
        ['a shared container name', '@layer a { .card { container: card / inline-size; } .panel { display: grid; container: card / inline-size; }\n\n@container card (inline-size > 20rem) { .title { display: block; } } }'],
        ['a name scoped to each anchor owner', '@layer a { .card { anchor-scope: --m; } .first { anchor-name: --m; } .second { position: relative; anchor-name: --m; } .tip { position: absolute; inset-block-start: anchor(end); position-anchor: --m; } }'],
        ['conditional keyframes with a shared name', '@layer a { @keyframes reveal { 0% { opacity: 0; } 100% { opacity: 1; } }\n\n@media (prefers-reduced-motion: reduce) { @keyframes reveal { 0% { opacity: 1; } 100% { opacity: 1; } } } .panel { animation: reveal 300ms; } }'],
        ['a registration without optional descriptors', "@property --progress { initial-value: 0; syntax: '<number>'; }\n\n@layer a { .progress { opacity: var(--progress); } }"],
        ['a shorthand registration', '@property --progress <number>: 0;\n\n@layer a { .progress { opacity: var(--progress); } }'],
        ['an alpha adjustment on a color token', '@layer tokens { :root { --accent: oklch(60% 0.02 200deg); } }\n\n@layer a { .panel { background-color: alpha(from var(--accent) / 0.5); } }'],
        ['a vendor-like substring in content', "@layer a { .warning::before { content: 'Build -release-candidate-4'; } }"],
        ['selectors of falling specificity over independent properties', '@layer a { .theme .title { display: block; } .title { opacity: 1; } }'],
        ['a dotted layer declared with nested blocks', '@layer widgets.parts;\n\n@layer widgets { @layer parts { .panel { display: block; } } }'],
    ] as const)('accepts %s', async ([, code]) => {
        const { rules } = await inWorkspace(code);

        expect(rules).toStrictEqual([]);
    });

    it.for([
        ['a conditional rule ahead of the rule that overrides it', '.page { @media (width > 40rem) { .label { opacity: 0.5; } } .label { opacity: 1; } }', '.page { @media (width > 40rem) { .label { opacity: 0.5; } } .label { opacity: 1; } }', []],
        ['each declaration run on its side of a nested rule', '.panel { display: grid;\n\n@media (width > 40rem) { opacity: 0.5; }\n\nopacity: 1;\nposition: relative; }', '.panel { display: grid;\n\n@media (width > 40rem) { opacity: 0.5; }\n\nposition: relative;\nopacity: 1; }', []],
        ['an all reset between unrelated declarations', '.label { opacity: 0.5; all: unset; display: grid; }', '.label { opacity: 0.5; all: unset; display: grid; }', []],
        [
            'a conflicting pair while independent declarations move',
            '.label { opacity: 0.5; position: relative; overflow-inline: visible; overflow: clip; text-overflow: ellipsis; }',
            '.label { position: relative; overflow-inline: visible; opacity: 0.5; overflow: clip; text-overflow: ellipsis; }',
            ['declaration-block-no-shorthand-property-overrides'],
        ],
        ['importance over source order', '.label { overflow-inline: clip !important; overflow: visible; text-overflow: ellipsis; }', '.label { overflow: visible; overflow-inline: clip !important; text-overflow: ellipsis; }', []],
        ['a longhand only the shorthand resets', '.label { border-image: linear-gradient(currentcolor, transparent) 1; border: 1px solid; }', '.label { border-image: linear-gradient(currentcolor, transparent) 1; border: 1px solid; }', ['declaration-block-no-shorthand-property-overrides']],
    ] as const)('keeps %s when fixing order', async ([, before, after, rules]) => {
        await expect(inWorkspace(`@layer a { ${before} }`, true)).resolves.toStrictEqual({ output: `@layer a { ${after} }`, rules });
    });

    it.for([
        ['a viewport unit that ignores browser bars', '@layer a { .sheet { min-block-size: 100vb; } }', 'defensive-css/require-dynamic-viewport-height'],
        ['an unused registration', '@property --unused <number>: 0;', 'projectwallace/no-unused-custom-properties'],
        ['one unused name in a registration list', "@property --used, --unused { initial-value: 0; syntax: '<number>'; }\n\n@layer a { .progress { opacity: var(--used); } }", 'projectwallace/no-unused-custom-properties'],
    ] as const)('reports %s', async ([, code, rule]) => {
        const { rules } = await inWorkspace(code);

        expect(rules).toStrictEqual([rule]);
    });

    it('reads the generated theme of the package that owns a sheet', async () => {
        const { results } = await stylelint.lint({
            code: '@layer components { @media (--columns-2) { .known { display: block; } }\n\n@media (--missing) { .unknown { display: block; } } }',
            codeFilename: fileURLToPath(new URL('../../../../../products/web/portfolio/site/theme.css', import.meta.url)),
            configFile: WORKSPACE_CONFIG,
        });

        expect(results[0]?.warnings).toMatchObject([{ rule: 'taraz/no-unknown-references', line: 3 }]);
    });
});
