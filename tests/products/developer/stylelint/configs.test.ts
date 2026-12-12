import plugins from '@rasm/stylelint';
import modern from '@rasm/stylelint/configs/modern';
import recommended from '@rasm/stylelint/configs/recommended';
import stylelint from 'stylelint';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PROP = /--[a-z-]+/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/stylelint presets', () => {
    it('exports all 15 rules from the plugin entrypoint', () => {
        expect(plugins).toHaveLength(15);
    });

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
            code: ['@layer components { .a { color: currentcolor; } }', '@layer components { .b { inset-inline-start: 50%; translate: -50% 0; text-overflow: ellipsis; opacity: if(media(width < 40rem): 0.5; else: 1); z-index: if(media(width < 40rem): 1; else: 2); order: if(media(width < 40rem): 1; else: 2); } }'].join(
                '\n',
            ),
            config: modern,
        });

        expect(new Set(result.results[0]?.warnings.map(({ rule }) => rule))).toStrictEqual(new Set(['rasm/no-logical-physical-translate', 'rasm/no-repeated-if-expression', 'rasm/require-ellipsis-contract', 'rasm/require-layer']));
    });

    it('accepts Chrome 158 @function calls alongside stylelint-config-standard while still rejecting invalid values', async () => {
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
            config: {
                extends: ['stylelint-config-standard', recommended],
            },
        });

        expect(validResult.results[0]?.invalidOptionWarnings).toStrictEqual([]);
        expect(validResult.results[0]?.warnings).toStrictEqual([]);

        const invalidResult = await stylelint.lint({
            code: ['@layer components {', '    .card {', '        width: bogus-value;', '    }', '}'].join('\n'),
            config: {
                extends: ['stylelint-config-standard', recommended],
            },
        });

        expect(invalidResult.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(['declaration-property-value-no-unknown']);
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
            config: {
                extends: ['@projectwallace/stylelint-plugin/configs/correctness', recommended],
            },
        });

        expect(result.results[0]?.warnings.map(({ rule, text }) => `${rule}:${String(CUSTOM_PROP.exec(text)?.[0])}`).toSorted()).toStrictEqual([
            'projectwallace/no-unused-custom-properties:--compact',
            'projectwallace/no-unused-custom-properties:--ignored-rhs',
            'projectwallace/no-unused-custom-properties:--unused-token',
        ]);
    });
});
