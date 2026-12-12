import modern from '@rasm/stylelint/configs/modern';
import recommended from '@rasm/stylelint/configs/recommended';
import stylelint from 'stylelint';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/stylelint presets', () => {
    it.for([
        { name: 'recommended', config: recommended },
        { name: 'modern', config: modern },
    ])('loads $name preset cleanly with zero invalidOptionWarnings', async ({ config }) => {
        const validSheet = ['@layer tokens { :root { --color-ink: oklch(24% 0.02 260deg); } }', '@layer components { .card { color: var(--color-ink); display: grid; grid-template-columns: minmax(0, 1fr); } }'].join('\n');

        const result = await stylelint.lint({ code: validSheet, config });

        expect(result.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('enforces core rules in recommended preset', async () => {
        const result = await stylelint.lint({
            code: ['.card { font-size: 16px; grid-template-columns: 1fr; --accent: oklch(50% 0.1 200deg); color: var(--missing); padding: --missing-fn(); }', '@media (--missing-mq) { .a { transition: --untyped 200ms; } }'].join('\n'),
            config: recommended,
        });

        expect(new Set(result.results[0]?.warnings.map(({ rule }) => rule))).toStrictEqual(
            new Set(['rasm/grid-minmax', 'rasm/no-raw-token-literals', 'rasm/no-unknown-custom-media', 'rasm/no-unknown-custom-properties', 'rasm/no-unknown-functions', 'rasm/require-layer', 'rasm/require-typed-property', 'rasm/shadow-dom-units']),
        );
    });

    it('avoids double-reporting hex and named colors alongside color-no-hex and color-named', async () => {
        const result = await stylelint.lint({
            code: '@layer components { .card { --hex: #ffffff; --named: rebeccapurple; --oklch: oklch(50% 0.1 200deg); } }',
            config: {
                extends: [recommended],
                rules: { 'color-no-hex': true, 'color-named': 'never' },
            },
        });

        expect(result.results[0]?.warnings.map(({ rule }) => rule).toSorted()).toStrictEqual(['color-named', 'color-no-hex', 'rasm/no-raw-token-literals']);
    });

    it('enforces Wave 2 modern rules in modern preset', async () => {
        const result = await stylelint.lint({
            code: ['@layer components { .a { color: currentcolor; } }', '@layer components { .b { color: currentcolor; } }'].join('\n'),
            config: modern,
        });

        expect(result.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(['rasm/require-layer']);
    });
});
