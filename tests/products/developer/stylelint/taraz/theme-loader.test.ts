import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';
import { describe, expect, it, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz/theme-loader', () => {
    it('feeds native Stylelint 18 rules and custom stylelint-taraz rules via referenceFiles', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-'));
        const virtualTheme = join(scratch.path, 'theme.config.ts');
        writeFileSync(virtualTheme, 'export default {};\n', 'utf-8');

        const generatedCss = [
            '@custom-media --compact (width < 40rem);',
            '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 0.5rem); }',
            '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
            '@layer tokens { :root { --color-ink: oklch(24% 0.02 260deg); --ease-out: cubic-bezier(0.2, 0, 0, 1); --space-s: 0.5rem; } }',
        ].join('\n');

        const reference = themeReference(virtualTheme, () => Promise.resolve(generatedCss));

        const validResult = await stylelint.lint({
            code: ['@layer components {', '    @media (--compact) {', '        .card {', '            color: var(--color-ink);', '            padding: var(--space-s);', '            --step-gap: --step(2);', '            transition: --progress 200ms var(--ease-out);', '        }', '    }', '}'].join('\n'),
            config: {
                plugins: [...taraz.plugins],
                referenceFiles: [reference],
                rules: {
                    'no-unknown-custom-media': true,
                    'value-type-custom-property-required-list': [['color', 'easing-function']],
                    'declaration-property-value-no-unknown': true,
                    'taraz/no-unknown-references': true,
                    'taraz/require-typed-property': true,
                },
            },
        });

        expect(validResult.results[0]?.warnings).toStrictEqual([]);

        const invalidResult = await stylelint.lint({
            code: '@layer components { @media (--missing) { .card { color: var(--missing-color); padding: --missing-fn(); } } }',
            config: {
                plugins: [...taraz.plugins],
                referenceFiles: [reference],
                rules: { 'taraz/no-unknown-references': true },
            },
        });

        expect(invalidResult.results[0]?.warnings.map(({ rule }) => rule)).toStrictEqual(['taraz/no-unknown-references', 'taraz/no-unknown-references', 'taraz/no-unknown-references']);
    });

    it('merges symbols across multiple referenceFiles without dropping definitions', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-multi-'));
        const themeA = join(scratch.path, 'tokens.ts');
        const themeB = join(scratch.path, 'media.ts');
        writeFileSync(themeA, 'export default {};\n', 'utf-8');
        writeFileSync(themeB, 'export default {};\n', 'utf-8');

        const refA = themeReference(themeA, () => Promise.resolve('@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }'));
        const refB = themeReference(themeB, () => Promise.resolve('@custom-media --wide (width >= 60rem); @function --double(--n <number>) { result: calc(var(--n) * 2); }'));

        const result = await stylelint.lint({
            code: '@layer components { @media (--wide) { .card { color: var(--brand); z-index: --double(2); } } }',
            config: {
                plugins: [...taraz.plugins],
                referenceFiles: [refA, refB],
                rules: { 'taraz/no-unknown-references': true },
            },
        });

        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('propagates render rejection to stylelint.lint', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-fail-'));
        const brokenTheme = join(scratch.path, 'broken.ts');
        writeFileSync(brokenTheme, 'export default {};\n', 'utf-8');

        const reference = themeReference(brokenTheme, () => Promise.reject(new Error('theme render failed')));

        await expect(
            stylelint.lint({
                code: '@layer components { .card { color: currentcolor; } }',
                config: {
                    plugins: [...taraz.plugins],
                    referenceFiles: [reference],
                    rules: { 'taraz/no-unknown-references': true },
                },
            }),
        ).rejects.toThrow('theme render failed');
    });

    it('renders once across every sheet one linter run lints', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-once-'));
        const virtualTheme = join(scratch.path, 'theme.config.ts');
        const sheets = ['a', 'b', 'c'].map((name) => join(scratch.path, `${name}.css`));
        writeFileSync(virtualTheme, 'export default {};\n', 'utf-8');
        sheets.forEach((sheet) => writeFileSync(sheet, '@layer components { .card { color: var(--brand); } }\n', 'utf-8'));

        const render = vi.fn<(file: string) => Promise<string>>(() => Promise.resolve('@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }'));
        const result = await stylelint.lint({
            files: sheets,
            config: {
                plugins: [...taraz.plugins],
                referenceFiles: [themeReference(virtualTheme, render)],
                rules: { 'taraz/no-unknown-references': true },
            },
        });

        expect(result.results.map((entry) => entry.warnings)).toStrictEqual([[], [], []]);
        expect(render).toHaveBeenCalledOnce();
    });
});
