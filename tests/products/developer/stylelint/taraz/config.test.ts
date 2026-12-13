import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PROP = /--[a-z-]+/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz config', () => {
    it('registers all 14 rules and enables each one', () => {
        expect(taraz.plugins).toHaveLength(14);
        expect(taraz.plugins.filter(({ ruleName }) => taraz.rules[ruleName] !== true)).toStrictEqual([]);
    });

    it('loads cleanly with zero invalidOptionWarnings', async () => {
        const validSheet = ['@layer tokens { :root { --color-ink: oklch(24% 0.02 260deg); } }', '@layer components { .card { color: var(--color-ink); display: grid; grid-template-columns: minmax(0, 1fr); } }'].join('\n');

        const result = await stylelint.lint({ code: validSheet, config: taraz });

        expect(result.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('enforces every rule family', async () => {
        const result = await stylelint.lint({
            code: [
                '.card { font-size: 16px; grid-template-columns: 1fr; --accent: oklch(50% 0.1 200deg); color: var(--missing); padding: --missing-fn(); }',
                '@media (--missing-mq) { .a { transition: --untyped 200ms; } }',
                '@layer components { .a { color: currentcolor; } }',
                '@layer components { .b { inset-inline-start: 50%; translate: -50% 0; text-overflow: ellipsis; opacity: if(media(width < 40rem): 0.5; else: 1); z-index: if(media(width < 40rem): 1; else: 2); order: if(media(width < 40rem): 1; else: 2); } }',
            ].join('\n'),
            config: taraz,
        });

        expect(new Set(result.results[0]?.warnings.map(({ rule }) => rule))).toStrictEqual(
            new Set(['taraz/grid-minmax', 'taraz/no-logical-physical-translate', 'taraz/no-raw-token-literals', 'taraz/no-repeated-if-expression', 'taraz/no-unknown-references', 'taraz/require-ellipsis-contract', 'taraz/require-layer', 'taraz/require-typed-property', 'taraz/shadow-dom-units']),
        );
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
