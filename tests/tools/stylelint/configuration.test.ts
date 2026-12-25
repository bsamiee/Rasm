import { fileURLToPath } from 'node:url';
import stylelint from 'stylelint';
import { expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const CONFIG = fileURLToPath(new URL('../../../.config/stylelint.config.ts', import.meta.url));

const rulesOf = async (code: string) => {
    const { results } = await stylelint.lint({ code, configFile: CONFIG });
    return results.flatMap(({ warnings, invalidOptionWarnings }) => [...warnings.map(({ rule }) => rule), ...invalidOptionWarnings.map(({ text }) => text)]);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    ['a shared container name', '@layer a { .card { container: card / inline-size; } .panel { display: grid; container: card / inline-size; }\n\n@container card (inline-size > 20rem) { .title { display: block; } } }'],
    ['a name scoped to each anchor owner', '@layer a { .card { anchor-scope: --m; } .first { anchor-name: --m; } .second { position: relative; anchor-name: --m; } .tip { position: absolute; inset-block-start: anchor(end); position-anchor: --m; } }'],
    ['conditional keyframes with a shared name', '@layer a { @keyframes reveal { 0% { opacity: 0; } 100% { opacity: 1; } }\n\n@media (prefers-reduced-motion: reduce) { @keyframes reveal { 0% { opacity: 1; } 100% { opacity: 1; } } } .panel { animation: reveal 300ms; } }'],
    ['a registration without optional descriptors', "@property --progress { initial-value: 0; syntax: '<number>'; }\n\n@layer a { .progress { opacity: var(--progress); } }"],
    ['a vendor-like substring in content', "@layer a { .warning::before { content: 'Build -release-candidate-4'; } }"],
    ['selectors of falling specificity over independent properties', '@layer a { .theme .title { display: block; } .title { opacity: 1; } }'],
    ['a shorthand registration', '@property --progress <number>: 0;\n\n@layer a { .progress { opacity: var(--progress); } }'],
    ['an alpha adjustment on a color token', '@layer tokens { :root { --accent: oklch(60% 0.02 200deg); } }\n\n@layer a { .panel { background-color: alpha(from var(--accent) / 0.5); } }'],
    ['a registered property a transition runs on', "@property --ramp { initial-value: 0; syntax: '<number>'; }\n\n@layer a { .shader { transition: --ramp 1ms, opacity 1s; } }"],
    ['a dotted layer declared with nested blocks', '@layer widgets.parts;\n\n@layer widgets { @layer parts { .panel { display: block; } } }'],
] as const)('accepts %s', async ([, code]) => {
    await expect(rulesOf(code)).resolves.toStrictEqual([]);
});

it.for([
    ['a viewport unit that ignores browser bars', '@layer a { .sheet { min-block-size: 100vb; } }', 'defensive-css/require-dynamic-viewport-height'],
    ['a color no sRGB screen shows', '@layer tokens { :root { --accent: oklch(70% 0.25 150deg); } }\n\n@layer a { .panel { color: var(--accent); } }', 'taraz/no-out-of-gamut-colors'],
    ['an unused shorthand registration', '@property --unused <number>: 0;', 'projectwallace/no-unused-custom-properties'],
    ['one unused name in a registration list', "@property --used, --unused { initial-value: 0; syntax: '<number>'; }\n\n@layer a { .progress { opacity: var(--used); } }", 'projectwallace/no-unused-custom-properties'],
] as const)('reports %s', async ([, code, rule]) => {
    await expect(rulesOf(code)).resolves.toStrictEqual([rule]);
});

it('reads the generated theme of the package that owns a sheet', async () => {
    const { results } = await stylelint.lint({ code: '@layer components { @media (--columns-2) { .known { display: block; } }\n\n@media (--missing) { .unknown { display: block; } } }', codeFilename: fileURLToPath(new URL('../../../products/web/portfolio/site/theme.css', import.meta.url)), configFile: CONFIG });

    expect(results[0]?.warnings).toMatchObject([{ rule: 'taraz/no-unknown-references', line: 3 }]);
});
