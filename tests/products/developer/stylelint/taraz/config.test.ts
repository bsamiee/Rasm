import { fileURLToPath } from 'node:url';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PROP = /--[a-z-]+/u;
const WORKSPACE_CONFIG = fileURLToPath(new URL('../../../../../.config/stylelint.config.ts', import.meta.url));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz config', () => {
    it.for([
        { description: 'a false primary setting', rule: 'taraz/grid-minmax', setting: false, detail: 'false' },
        { description: 'a scalar secondary setting', rule: 'taraz/grid-minmax', setting: [true, 'bad-options'], detail: 'bad-options' },
        { description: 'an unsupported grid axis', rule: 'taraz/grid-minmax', setting: [true, { axes: ['diagonal'] }], detail: 'diagonal' },
        { description: 'a malformed selector pattern', rule: 'taraz/grid-minmax', setting: [true, { ignoreSelectors: ['/[unclosed/'] }], detail: '/[unclosed/' },
        { description: 'an unknown inherited option name', rule: 'taraz/grid-minmax', setting: [true, { constructor: true }], detail: 'constructor' },
        { description: 'a one-property repetition threshold', rule: 'taraz/no-repeated-if-expression', setting: [true, { threshold: 1 }], detail: 'threshold' },
        { description: 'a one-index variant run', rule: 'taraz/no-variant-ladder', setting: [true, { minRun: 1 }], detail: 'minRun' },
        { description: 'an unsupported color exemption', rule: 'taraz/no-raw-token-literals', setting: [true, { ignoreColorSyntaxes: ['oklch'] }], detail: 'oklch' },
        { description: 'an unknown Shadow DOM merge mode', rule: 'taraz/shadow-dom-units', setting: [true, { mode: 'combine' }], detail: 'combine' },
    ])('rejects $description', async ({ rule, setting, detail }) => {
        const result = await stylelint.lint({
            code: '@layer components { .panel { display: grid; grid-template-columns: 1fr; } }',
            config: { plugins: [...taraz.plugins], rules: { [rule]: setting } },
        });

        const invalid = result.results[0]?.invalidOptionWarnings;

        expect(invalid).toHaveLength(1);
        expect(invalid?.[0]?.text).toContain(detail);
        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('applies an explicit warning severity to a grid diagnostic', async () => {
        const result = await stylelint.lint({
            code: '@layer components { .panel { display: grid; grid-template-columns: 1fr; } }',
            config: { extends: [taraz], rules: { 'taraz/grid-minmax': [true, { severity: 'warning' }] } },
        });

        expect(result.results[0]?.warnings.map(({ rule, severity }) => ({ rule, severity }))).toStrictEqual([{ rule: 'taraz/grid-minmax', severity: 'warning' }]);
    });

    it('leaves hex and named colors to color-no-hex and color-named', async () => {
        const result = await stylelint.lint({
            code: '@layer components { .card { --hex: #ffffff; --named: rebeccapurple; --oklch: oklch(50% 0.1 200deg); } }',
            config: { extends: [taraz] },
        });

        expect(result.results[0]?.warnings.map(({ rule }) => rule).toSorted()).toStrictEqual(['color-named', 'color-no-hex', 'taraz/no-raw-token-literals']);
    });

    it('leaves registration syntax grammar to syntax-string-no-invalid', async () => {
        const result = await stylelint.lint({ code: '@property --gap { syntax: "<length> <percentage>"; inherits: false; initial-value: 0px; }', config: { extends: [taraz] } });

        expect(result.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(['syntax-string-no-invalid']);
    });

    it('reports literal colors in curly function arguments that native rules skip', async () => {
        const result = await stylelint.lint({
            code: '@function --pass(--arg) { result: var(--arg); }\n@layer components {\n  .card { --fg: --pass({red}); --bg: --pass({#abc}); }\n}',
            config: taraz,
        });

        expect(result.results[0]?.warnings.map(({ rule, text }) => ({ rule, text }))).toStrictEqual([
            { rule: 'taraz/no-raw-token-literals', text: 'Unexpected raw token literal "red" in custom property "--fg" outside token layers (taraz/no-raw-token-literals)' },
            { rule: 'taraz/no-raw-token-literals', text: 'Unexpected raw token literal "#abc" in custom property "--bg" outside token layers (taraz/no-raw-token-literals)' },
        ]);
    });

    it('checks custom function preludes and declaration values alongside stylelint-config-standard', async () => {
        const validResult = await stylelint.lint({
            code: [
                '@function --step(--n <number>) returns <length> {',
                '    result: calc(var(--n) * 0.5rem);',
                '}',
                '',
                '@function --double(--n <number>) returns <number> {',
                '    result: calc(var(--n) * 2);',
                '}',
                '',
                '@function --tint(--base <color>, --pct <percentage>) returns <color> {',
                '    result: color-mix(in oklch, var(--base) var(--pct), transparent);',
                '}',
                '',
                '@layer components {',
                '    .card {',
                '        padding: --step(2);',
                '        z-index: --double(2);',
                '        color: --tint(currentcolor, 50%);',
                '    }',
                '}',
            ].join('\n'),
            config: { extends: ['stylelint-config-standard', taraz] },
        });

        expect(validResult.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(validResult.results[0]?.warnings).toStrictEqual([]);

        const invalidResult = await stylelint.lint({
            code: ['@function --tint(--base <color> --pct <percentage>) returns <color> {', '    result: var(--base);', '}', '', '@layer components {', '    .card {', '        width: bogus-value;', '    }', '}'].join('\n'),
            config: { extends: ['stylelint-config-standard', taraz] },
        });

        expect(invalidResult.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(['at-rule-prelude-no-invalid', 'declaration-property-value-no-unknown']);
    });

    it('tracks style() custom property reads in patched projectwallace/no-unused-custom-properties', async () => {
        const result = await stylelint.lint({
            code: [
                '@layer tokens {',
                '    :root {',
                '        --mode: compact;',
                '        --tone: dark;',
                '        --compact: 1;',
                '        --used: 2;',
                '        --ignored-rhs: 3;',
                '        --unused-token: 1rem;',
                '    }',
                '}',
                '',
                '@layer components {',
                '    .card {',
                '        padding: if(style(--mode: --compact): 0.5rem; style(--mode: var(--used) --ignored-rhs): 0.75rem; else: 1rem);',
                '    }',
                '',
                '    @container style(--tone: dark) {',
                '        .card {',
                '            color: currentcolor;',
                '        }',
                '    }',
                '}',
            ].join('\n'),
            config: { extends: ['@projectwallace/stylelint-plugin/configs/correctness', taraz] },
        });

        expect(result.results[0]?.warnings.map(({ rule, text }) => `${rule}:${String(CUSTOM_PROP.exec(text)?.[0])}`).toSorted()).toStrictEqual([
            'projectwallace/no-unused-custom-properties:--compact',
            'projectwallace/no-unused-custom-properties:--ignored-rhs',
            'projectwallace/no-unused-custom-properties:--unused-token',
        ]);
    });
});

describe('workspace Stylelint configuration', () => {
    it.each([
        [
            'a shared container name',
            `@layer components {
            .card { container: card / inline-size; }
            .panel { display: grid; container: card / inline-size; }

            @container card (inline-size > 20rem) {
                .title { display: block; }
            }
        }`,
        ],
        [
            'a name scoped to each anchor owner',
            `@layer components {
            .card { anchor-scope: --marker; }
            .first { anchor-name: --marker; }
            .second { position: relative; anchor-name: --marker; }
            .tip { position: absolute; inset-block-start: anchor(end); position-anchor: --marker; }
        }`,
        ],
        [
            'conditional keyframes with a shared animation name',
            `@layer motion {
            @keyframes reveal {
                0% { opacity: 0; }
                100% { opacity: 1; }
            }

            @media (prefers-reduced-motion: reduce) {
                @keyframes reveal {
                    0% { opacity: 1; }
                    100% { opacity: 1; }
                }
            }

            .panel { animation: reveal 300ms; }
        }`,
        ],
        [
            'a typed registration with optional descriptors',
            `@property --progress {
            initial-value: 0;
            syntax: '<number>';
        }

        @layer components {
            .progress { opacity: var(--progress); }
        }`,
        ],
        [
            'a shorthand registration',
            `@property --progress <number>: 0;

        @layer components {
            .progress { opacity: var(--progress); }
        }`,
        ],
        [
            'an alpha adjustment on a color token',
            `@layer tokens {
            :root { --accent: oklch(60% 0.02 200deg); }
        }

        @layer components {
            .panel { background-color: alpha(from var(--accent) / 0.5); }
        }`,
        ],
        [
            'a vendor-like substring in ordinary content',
            `@layer components {
            .warning::before { content: 'Build -release-candidate-4'; }
        }`,
        ],
        [
            'selectors of different specificity that set independent properties',
            `@layer components {
            .theme .title { display: block; }
            .title { opacity: 1; }
        }`,
        ],
        [
            'a dotted layer declared with nested blocks',
            `@layer widgets.parts;

        @layer widgets {
            @layer parts {
                .panel { display: block; }
            }
        }`,
        ],
    ])('accepts %s', async (_, code) => {
        const result = await stylelint.lint({ code, configFile: WORKSPACE_CONFIG });

        expect(result.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('keeps a conditional branch ahead of the later rule that overrides it', async () => {
        const code = `@layer components {
            .page {
                @media (width > 40rem) {
                    .label { opacity: 0.5; }
                }

                .label { opacity: 1; }
            }
        }`;
        const result = await stylelint.lint({ code, configFile: WORKSPACE_CONFIG, fix: true });

        expect(result.results[0]?.warnings).toStrictEqual([]);
        expect(result.code).toBe(code);
    });

    it('fails its viewport finding as an error', async () => {
        const result = await stylelint.lint({
            code: '@layer components { .sheet { min-block-size: 100vb; } }',
            configFile: WORKSPACE_CONFIG,
        });

        expect(result.results[0]?.warnings.map(({ rule, severity }) => ({ rule, severity }))).toStrictEqual([{ rule: 'defensive-css/require-dynamic-viewport-height', severity: 'error' }]);
    });

    it('sorts each declaration run without moving the conditional rule across declarations', async () => {
        const code = `@layer components {
            .panel {
                display: grid;

                @media (width > 40rem) { opacity: 0.5; }

                opacity: 1;
                position: relative;
            }
        }`;
        const result = await stylelint.lint({ code, configFile: WORKSPACE_CONFIG, fix: true });

        expect(result.results[0]?.warnings).toStrictEqual([]);
        expect(result.code).toBe(code.replace('opacity: 1;\n                position: relative;', 'position: relative;\n                opacity: 1;'));
    });

    it.each([
        ['overlapping overflow declarations', 'overflow-inline: visible; overflow: clip; text-overflow: ellipsis;', 'overflow-inline: visible; overflow: clip; text-overflow: ellipsis;', ['declaration-block-no-shorthand-property-overrides']],
        ['an all reset between unrelated declarations', 'opacity: 0.5; all: unset; display: grid;', 'opacity: 0.5; all: unset; display: grid;', []],
        [
            'independent declarations before a conflicting pair',
            'opacity: 0.5; position: relative; overflow-inline: visible; overflow: clip; text-overflow: ellipsis;',
            'position: relative; overflow-inline: visible; opacity: 0.5; overflow: clip; text-overflow: ellipsis;',
            ['declaration-block-no-shorthand-property-overrides'],
        ],
        ['overlapping declarations with different importance', 'overflow-inline: clip !important; overflow: visible; text-overflow: ellipsis;', 'overflow: visible; overflow-inline: clip !important; text-overflow: ellipsis;', []],
    ])('preserves the cascade for %s when fixing order', async (_description, before, after, warnings) => {
        const result = await stylelint.lint({
            code: `@layer components { .label { ${before} } }`,
            configFile: WORKSPACE_CONFIG,
            fix: true,
        });

        expect(result.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(warnings);
        expect(result.code).toBe(`@layer components { .label { ${after} } }`);
    });

    it.each([
        ['border-image: linear-gradient(currentcolor, transparent) 1;', 'border: 1px solid;'],
        ['border-image-slice: 15%;', 'border: 1px solid;'],
    ])('keeps reset-only declaration %s before %s', async (longhand, shorthand) => {
        const code = `@layer components { .label { ${longhand} ${shorthand} } }`;
        const result = await stylelint.lint({ code, configFile: WORKSPACE_CONFIG, fix: true });

        expect(result.code).toBe(code);
    });

    it.each([
        '@property --unused <number>: 0;',
        `@property --used, --unused {
            initial-value: 0;
            syntax: '<number>';
        }

        @layer components {
            .progress { opacity: var(--used); }
        }`,
    ])('reports the unused registered name in %s', async (code) => {
        const result = await stylelint.lint({
            code,
            configFile: WORKSPACE_CONFIG,
        });

        expect(result.results[0]?.warnings.map(({ rule, text }) => ({ rule, text }))).toStrictEqual([{ rule: 'projectwallace/no-unused-custom-properties', text: 'Unexpected unused custom property "--unused" (projectwallace/no-unused-custom-properties)' }]);
    });

    it('reads the generated theme through the owning package reference files', async () => {
        const result = await stylelint.lint({
            code: `@layer components {
                @media (--columns-2) {
                    .known { display: block; }
                }

                @media (--missing-cols) {
                    .unknown { display: block; }
                }
            }`,
            codeFilename: fileURLToPath(new URL('../../../../../products/web/portfolio/site/theme.css', import.meta.url)),
            configFile: WORKSPACE_CONFIG,
        });

        expect(result.results[0]?.warnings.map(({ rule, line }) => ({ rule, line }))).toStrictEqual([{ rule: 'taraz/no-unknown-references', line: 6 }]);
    });
});
