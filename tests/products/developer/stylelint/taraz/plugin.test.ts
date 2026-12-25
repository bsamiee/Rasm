import stylelint from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

describe('stylelint plugin configuration', () => {
    it.for([
        { description: 'a false primary setting', rule: 'taraz/no-overflowing-grid-tracks', setting: false, detail: 'false' },
        { description: 'a scalar secondary setting', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, 'bad-options'], detail: 'bad-options' },
        { description: 'a value outside an option', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, { axes: ['diagonal'] }], detail: 'diagonal' },
        { description: 'a malformed pattern', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, { ignoreSelectors: ['/[unclosed/'] }], detail: '/[unclosed/' },
        { description: 'an option name every object inherits', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, { constructor: true }], detail: 'constructor' },
        { description: 'a threshold every condition reaches', rule: 'taraz/no-repeated-if-expression', setting: [true, { threshold: 1 }], detail: 'threshold' },
    ])('refuses $description', async ({ rule, setting, detail }) => {
        const { results } = await stylelint.lint({ code: '.panel { grid-template-columns: 1fr; }', config: { plugins: [...plugin.plugins], rules: { [rule]: setting } } });

        expect(results.map(({ invalidOptionWarnings, warnings }) => ({ invalid: invalidOptionWarnings.map(({ text }) => text), warnings }))).toStrictEqual([{ invalid: [expect.stringContaining(detail)], warnings: [] }]);
    });

    it('reports with the severity a setting names', async () => {
        const { results } = await stylelint.lint({ code: '@layer a { .panel { grid-template-columns: 1fr; } }', config: { extends: [plugin], rules: { 'taraz/no-overflowing-grid-tracks': [true, { severity: 'warning' }] } } });

        expect(results[0]?.warnings).toMatchObject([{ rule: 'taraz/no-overflowing-grid-tracks', severity: 'warning' }]);
    });

    it.for([
        { extended: [plugin], description: 'one report for each raw color', code: '@layer a { .card { --hex: #ffffff; --named: rebeccapurple; --oklch: oklch(50% 0.05 200deg); } }', rules: ['color-named', 'color-no-hex', 'taraz/no-raw-token-literals'] },
        { extended: [plugin], description: 'one report for an invalid registration', code: '@property --gap { syntax: "<length> <percentage>"; inherits: false; initial-value: 0px; }', rules: ['syntax-string-no-invalid'] },
        { extended: [plugin], description: 'reports for colors in curly arguments, which native rules skip', code: '@function --pass(--arg) { result: var(--arg); } @layer a { .card { --fg: --pass({red}); --bg: --pass({#abc}); } }', rules: ['taraz/no-raw-token-literals', 'taraz/no-raw-token-literals'] },
        { extended: ['stylelint-config-standard', plugin], description: 'no report for valid custom functions', code: '@function --step(--n <number>, --pct <percentage>) returns <length> {\n    result: calc(var(--n) * 0.5rem);\n}\n\n@layer a {\n    .card {\n        padding: --step(2, 50%);\n    }\n}', rules: [] },
        {
            extended: ['stylelint-config-standard', plugin],
            description: 'native reports for an invalid prelude and value',
            code: '@function --tint(--base <color> --pct <percentage>) returns <color> {\n    result: var(--base);\n}\n\n@layer a {\n    .card {\n        width: bogus-value;\n    }\n}',
            rules: ['at-rule-prelude-no-invalid', 'declaration-property-value-no-unknown'],
        },
    ])('gives $description', async ({ extended, code, rules }) => {
        const { results } = await stylelint.lint({ code, config: { extends: extended } });

        expect(results.flatMap(({ warnings }) => warnings.map(({ rule }) => rule)).toSorted()).toStrictEqual(rules);
    });
});
