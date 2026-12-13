import { fileURLToPath } from 'node:url';
import { Record } from 'effect';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PROP = /--[a-z-]+/u;
const WORKSPACE_CONFIG = fileURLToPath(new URL('../../../../../.config/stylelint.config.ts', import.meta.url));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz config', () => {
    it('enables each registered Taraz rule exactly once', () => {
        expect(
            Record.keys(taraz.rules)
                .filter((name) => name.startsWith('taraz/'))
                .toSorted(),
        ).toStrictEqual(taraz.plugins.map(({ ruleName }) => ruleName).toSorted());
        expect(taraz.plugins.every(({ ruleName }) => taraz.rules[ruleName] === true)).toBe(true);
    });

    it('loads cleanly with zero invalidOptionWarnings', async () => {
        const validSheet = ['@layer tokens { :root { --color-ink: oklch(24% 0.02 260deg); } }', '@layer components { .card { color: var(--color-ink); display: grid; grid-template-columns: minmax(0, 1fr); } }'].join('\n');

        const result = await stylelint.lint({ code: validSheet, config: taraz });

        expect(result.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('leaves hex and named colors to color-no-hex and color-named', async () => {
        const result = await stylelint.lint({
            code: '@layer components { .card { --hex: #ffffff; --named: rebeccapurple; --oklch: oklch(50% 0.1 200deg); } }',
            config: { extends: [taraz] },
        });

        expect(result.results[0]?.warnings.map(({ rule }) => rule).toSorted()).toStrictEqual(['color-named', 'color-no-hex', 'taraz/no-raw-token-literals']);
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
            .panel { container: card / inline-size; }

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
            .second { anchor-name: --marker; }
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

    it.each(['constructor', 'toString'])('reports the unknown option %s even when the key exists on Object.prototype', async (key) => {
        const result = await stylelint.lint({
            code: '@layer components { .panel { display: block; } }',
            config: { extends: [taraz], rules: { 'taraz/grid-minmax': [true, { [key]: true }] } },
        });

        expect(result.results[0]?.invalidOptionWarnings).toHaveLength(1);
        expect(result.results[0]?.invalidOptionWarnings[0]?.text).toContain(key);
    });
});
