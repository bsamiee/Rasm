import { fileURLToPath } from 'node:url';
import { Stylelint } from '@rasm/stylelint';
import stylelint, { type Config } from 'stylelint';
import { describe, expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = (code: string, rules: NonNullable<Config['rules']>, options?: { readonly codeFilename?: string; readonly fix?: boolean; readonly extends?: Config['extends']; readonly plugins?: readonly string[] }) =>
    stylelint.lint({
        code,
        ...(options?.codeFilename !== undefined && { codeFilename: options.codeFilename }),
        ...(options?.fix !== undefined && { fix: options.fix }),
        config: {
            ...(options?.extends !== undefined && { extends: options.extends }),
            plugins: [...Stylelint.plugins, ...(options?.plugins ?? [])],
            languageOptions: { syntax: Stylelint.syntax },
            rules,
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/stylelint', () => {
    describe('rasm/grid-minmax', () => {
        it.for([
            { case: 'bare fr column track', code: '@layer components { .grid { grid-template-columns: 1fr 2fr; } }', expected: 2, fixed: '@layer components { .grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); } }' },
            { case: 'bare fr inside repeat()', code: '@layer components { .grid { grid-template-columns: repeat(3, 1fr); } }', expected: 1, fixed: '@layer components { .grid { grid-template-columns: repeat(3, minmax(0, 1fr)); } }' },
            { case: 'bare fr in auto rows', code: '@layer components { .grid { grid-auto-rows: 1fr; } }', expected: 1, fixed: '@layer components { .grid { grid-auto-rows: minmax(0, 1fr); } }' },
            {
                case: 'bare fr inside Chrome 158 if()',
                code: '@layer components { .grid { grid-template-columns: if(style(--dense: 1): 1fr 1fr; else: minmax(0, 1fr)); } }',
                expected: 2,
                fixed: '@layer components { .grid { grid-template-columns: if(style(--dense: 1): minmax(0, 1fr) minmax(0, 1fr); else: minmax(0, 1fr)); } }',
            },
            { case: 'bounded minmax() and fit-content()', code: '@layer components { .grid { grid-template-columns: minmax(0, 1fr) fit-content(1fr); } }', expected: 0, fixed: '@layer components { .grid { grid-template-columns: minmax(0, 1fr) fit-content(1fr); } }' },
        ])('reports $expected warning(s) and autofixes $case', async ({ code, expected, fixed }) => {
            const checked = await lint(code, { 'rasm/grid-minmax': true });
            const repaired = await lint(code, { 'rasm/grid-minmax': true }, { fix: true });

            expect(checked.results[0]?.warnings).toHaveLength(expected);
            expect(repaired.code).toBe(fixed);
        });
    });

    describe('rasm/document-declaration-property-unit-disallowed-list', () => {
        const ruleConfig = [{ '/^(font|font-size|line-height)$/i': ['px'] }, { isolated: { '/.*/': ['rem'] } }] as const;

        it.for([
            { case: 'px font-size in document stylesheet', code: '@layer components { .title { font-size: 16px; } }', expected: 1 },
            { case: 'rem font-size in document stylesheet', code: '@layer components { .title { font-size: 1rem; } }', expected: 0 },
            { case: 'rem inside layered :host Shadow DOM sheet', code: '@layer components { :host { padding: 1rem; } }', expected: 1 },
            { case: 'px and em inside layered :host Shadow DOM sheet', code: '@layer components { :host { all: initial; font-size: 14px; padding: 0.5em; } }', expected: 0 },
        ])('reports $expected warning(s) for $case', async ({ code, expected }) => {
            const result = await lint(code, { 'rasm/document-declaration-property-unit-disallowed-list': ruleConfig });

            expect(result.results[0]?.warnings).toHaveLength(expected);
        });
    });

    describe('rasm/document-no-unknown-custom-properties', () => {
        it.for([
            { case: 'token defined in virtual tokenSheets', code: '@layer components { .box { color: var(--color-accent); padding: var(--space-s); } }', expected: 0 },
            { case: 'unknown custom property', code: '@layer components { .box { color: var(--missing-token); } }', expected: 1 },
            { case: 'caller-configured runtime property', code: '@layer components { .box { block-size: var(--panel-block); } }', expected: 0 },
            { case: 'fallback-guarded custom property', code: '@layer components { .box { aspect-ratio: var(--ratio, 1); } }', expected: 0 },
            { case: 'parameter scoped to @function', code: '@layer components { @function --double(--n <number>) returns <number> { result: calc(var(--n) * 2); } }', expected: 0 },
            { case: 'unknown property inside @function', code: '@layer components { @function --double(--n <number>) returns <number> { result: calc(var(--n) * var(--bogus)); } }', expected: 1 },
        ])('reports $expected warning(s) for $case', async ({ code, expected }) => {
            const result = await lint(
                code,
                {
                    'rasm/document-no-unknown-custom-properties': [
                        true,
                        {
                            tokenSheets: () => Promise.resolve(['@layer tokens { :root { --color-accent: oklch(67.75% 0.1815 288.2deg); --space-s: 1rem; } }']),
                            runtimeProperties: ['--panel-block'],
                        },
                    ],
                },
                { codeFilename: '/virtual/component.css' },
            );

            expect(result.results[0]?.warnings).toHaveLength(expected);
        });
    });

    describe('rasm/document-no-unknown-custom-media', () => {
        it.for([
            { case: 'custom media defined in tokenSheets', code: '@layer components { @media (--columns-2) { .grid { display: grid; } } }', expected: 0 },
            { case: 'unknown custom media', code: '@layer components { @media (--columns-9) { .grid { display: grid; } } }', expected: 1 },
        ])('reports $expected warning(s) for $case', async ({ code, expected }) => {
            const result = await lint(code, { 'rasm/document-no-unknown-custom-media': [true, { tokenSheets: () => Promise.resolve(['@custom-media --columns-2 (width >= 60ch);']) }] }, { codeFilename: '/virtual/layout.css' });

            expect(result.results[0]?.warnings).toHaveLength(expected);
        });
    });

    describe('rasm/no-raw-literals-in-custom-properties', () => {
        it.for([
            { case: 'oklch() inside @layer tokens', code: '@layer tokens { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }', expected: 0 },
            { case: 'oklch() outside @layer tokens', code: '@layer components { .card { --accent: oklch(67.75% 0.1815 288.2deg); } }', expected: 1 },
            { case: 'cubic-bezier() outside @layer tokens', code: '@layer components { .card { --ease: cubic-bezier(0.2, 0, 0, 1); } }', expected: 1 },
            { case: 'hex color outside @layer tokens', code: '@layer components { .card { --tint: #9580ff; } }', expected: 1 },
            { case: 'named color outside @layer tokens', code: '@layer components { .card { --tint: rebeccapurple; } }', expected: 1 },
            { case: 'color-mix over var() and transparent outside @layer tokens', code: '@layer components { .card { --tint: color-mix(in oklab, var(--accent) 50%, transparent); } }', expected: 0 },
            { case: 'raw hex smuggled inside color-mix() outside @layer tokens', code: '@layer components { .card { --tint: color-mix(in oklab, #ffffff 50%, transparent); } }', expected: 1 },
        ])('reports $expected warning(s) for $case', async ({ code, expected }) => {
            const result = await lint(code, { 'rasm/no-raw-literals-in-custom-properties': true });

            expect(result.results[0]?.warnings).toHaveLength(expected);
        });
    });

    describe('rasm/require-layer', () => {
        it.for([
            { case: 'rules inside named @layer', code: '@layer reset, components; @layer components { .card { display: block; } }', expected: 0 },
            { case: 'unlayered top-level rule', code: ':host { display: block; }', expected: 1 },
            { case: 'rule inside anonymous @layer', code: '@layer { .card { display: block; } }', expected: 1 },
            { case: 'rule inside top-level @media without @layer', code: '@media (width >= 40rem) { .card { display: block; } }', expected: 1 },
            { case: 'top-level @property and @font-face registrations', code: '@property --scale { syntax: "<number>"; inherits: false; initial-value: 1; }', expected: 0 },
        ])('reports $expected warning(s) for $case', async ({ code, expected }) => {
            const result = await lint(code, { 'rasm/require-layer': true });

            expect(result.results[0]?.warnings).toHaveLength(expected);
        });
    });

    describe('Chrome 158 syntax and patched projectwallace style() tracking', () => {
        it('accepts Chrome 158 syntax without parser crashes or unknown-value warnings', async () => {
            const code = [
                '@layer components {',
                '    @function --double(--n <number>) returns <number> { result: calc(var(--n) * 2); }',
                '    .card {',
                '        corner-shape: squircle;',
                '        text-fit: grow consistent;',
                '        animation-trigger: --reveal play-once;',
                '        timeline-trigger: --reveal view();',
                '        trigger-scope: --reveal;',
                '        z-index: sibling-index();',
                '        order: sibling-count();',
                '        opacity: attr(data-alpha type(<number>), 1);',
                '        color: if(style(--active: 1): transparent; else: currentcolor);',
                '    }',
                '    @container scroll-state(stuck: top) {',
                '        .card { opacity: 0.9; }',
                '    }',
                '}',
            ].join('\n');

            const result = await lint(code, {
                'at-rule-no-unknown': true,
                'at-rule-prelude-no-invalid': true,
                'declaration-property-value-no-unknown': true,
                'function-no-unknown': true,
                'property-no-unknown': true,
            });

            expect(result.results[0]?.warnings).toStrictEqual([]);
        });

        it('tracks custom properties read via style() inside if() and @container preludes', async () => {
            const code = [
                '@layer tokens {',
                '    :root {',
                '        --flag-if: 1;',
                '        --flag-bool: 1;',
                '        --flag-container: 1;',
                '        --flag-range: 2;',
                '        --truly-unused: 0;',
                '    }',
                '}',
                '@layer components {',
                '    .item {',
                '        color: if(style(--flag-if: 1) and style(--flag-bool): currentcolor; else: transparent);',
                '    }',
                '    @container style(--flag-container: 1) and style(--flag-range > 0) {',
                '        .item { opacity: 0.8; }',
                '    }',
                '}',
            ].join('\n');

            const result = await lint(code, { 'projectwallace/no-unused-custom-properties': true }, { plugins: [fileURLToPath(import.meta.resolve('@projectwallace/stylelint-plugin'))] });

            expect(result.results[0]?.warnings.map(({ text }) => text)).toStrictEqual(['Unexpected unused custom property "--truly-unused" (projectwallace/no-unused-custom-properties)']);
        });
    });
});
