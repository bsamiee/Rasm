import { Session } from 'node:inspector/promises';
import stylelint from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE = new URL('.', import.meta.resolve('stylelint-taraz')).href;

const callCounts = async () => {
    const session = new Session();
    session.connect();
    await session.post('Profiler.enable');
    await session.post('Profiler.startPreciseCoverage', { callCount: true });
    return {
        count: async (units: number): Promise<ReadonlyMap<string, number>> => {
            const code = Array.from(
                { length: units },
                (_, index) => `
    @property --p${index} { syntax: '<number>'; inherits: false; initial-value: ${index}; }
    @custom-media --m${index} (width > ${index}px);
    @keyframes k${index} { to { opacity: ${index}; } }
    @function --f${index}(--x <length>) { --y: calc(var(--x) * ${index}); result: var(--y); }
    @layer l${index} { .a${index} { --c: var(--p${index}); width: --f${index}(1px); transition: --p${index} 1s; animation: k${index} 1s; text-overflow: ellipsis; field-sizing: content; & .b { backdrop-filter: blur(1px); } } }
    @layer l${index} { .t${index} { inset-inline-start: 0; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } @starting-style { opacity: 0; } } }
    @media (--m${index}) { .v${index}--a { color: oklch(70% 0.25 150deg); padding: if(media(--m${index}): 1px; else: 0); --i${index}-light: #fff; --i${index}-dark: #000; } }
    .n${index}:nth-child(1) { order: ${index}; } .n${index}:nth-child(2) { order: 1${index}; } .n${index}:nth-child(3) { order: 2${index}; }`,
            ).join('');
            await session.post('Profiler.takePreciseCoverage');
            await stylelint.lint({ code, config: { plugins: [...plugin.plugins], rules: Object.fromEntries(plugin.plugins.map(({ ruleName }) => [ruleName, true])) } });
            const { result } = await session.post('Profiler.takePreciseCoverage');
            const scripts = result.filter(({ url }) => url.startsWith(SOURCE) || url.includes('/effect/'));
            return new Map(scripts.flatMap(({ url, functions }) => functions.flatMap(({ functionName, ranges }) => ranges.slice(0, 1).map((range) => [`${url}:${functionName}:${range.startOffset}`, range.count] as const))));
        },
        [Symbol.asyncDispose]: async () => {
            await session.post('Profiler.disable');
            session.disconnect();
        },
    };
};

const findGrowth = (small: ReadonlyMap<string, number>, large: ReadonlyMap<string, number>, factor: number) => [...large].filter(([name, calls]) => calls > factor * Math.max(small.get(name) ?? 0, 1));

// --- [TESTS] ---------------------------------------------------------------------------

describe('stylelint plugin configuration', () => {
    it.for([
        { description: 'a false primary setting', rule: 'taraz/no-overflowing-grid-tracks', setting: false, reason: /Expected true/v },
        { description: 'a scalar secondary setting', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, 'bad-options'], reason: /Expected object/v },
        { description: 'each value outside its option', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, { axes: ['diagonal'], ignoreSelectors: ['/[unclosed/'] }], reason: /Expected "columns" \| "rows" at \["axes"\]\[0\].*regular expressions at \["ignoreSelectors"\]/v },
        { description: 'an option name every object inherits', rule: 'taraz/no-overflowing-grid-tracks', setting: [true, { constructor: true }], reason: /at \["constructor"\]/v },
        { description: 'a threshold every condition reaches', rule: 'taraz/no-repeated-if-expression', setting: [true, { threshold: 1 }], reason: /greater than or equal to 2 at \["threshold"\]/v },
    ])('refuses $description and says why', async ({ rule, setting, reason }) => {
        const { results } = await stylelint.lint({ code: '.panel { grid-template-columns: 1fr; }', config: { plugins: [...plugin.plugins], rules: { [rule]: setting } } });

        expect(results.map(({ invalidOptionWarnings, warnings }) => ({ invalid: invalidOptionWarnings.map(({ text }) => text), warnings }))).toStrictEqual([{ invalid: [expect.stringMatching(reason)], warnings: [] }]);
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

    it('does work in proportion to a sheet, in every function of the plugin', async () => {
        await using profile = await callCounts();
        await profile.count(1);
        const small = await profile.count(15);
        const large = await profile.count(150);

        expect(findGrowth(small, large, 20)).toStrictEqual([]);
        expect([...large.keys()].filter((name) => name.startsWith(SOURCE)).length).toBeGreaterThan(100);
    });
});
