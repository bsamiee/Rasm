import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import plugins from '@rasm/stylelint';
import { themeReference } from '@rasm/stylelint/theme-loader';
import stylelint from 'stylelint';
import { describe, expect, it, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/stylelint/theme-loader', () => {
    it('feeds native Stylelint 18 rules and custom @rasm/stylelint rules via referenceFiles', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'rasm-stylelint-'));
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
                plugins: [...plugins],
                referenceFiles: [reference],
                rules: {
                    'no-unknown-custom-media': true,
                    'value-type-custom-property-required-list': [['color', 'easing-function']],
                    'declaration-property-value-no-unknown': true,
                    'rasm/no-unknown-custom-properties': true,
                    'rasm/no-unknown-custom-media': true,
                    'rasm/no-unknown-functions': true,
                    'rasm/require-typed-property': true,
                },
            },
        });

        expect(validResult.results[0]?.warnings).toStrictEqual([]);

        const invalidResult = await stylelint.lint({
            code: '@layer components { @media (--missing) { .card { color: var(--missing-color); padding: --missing-fn(); } } }',
            config: {
                plugins: [...plugins],
                referenceFiles: [reference],
                rules: {
                    'rasm/no-unknown-custom-properties': true,
                    'rasm/no-unknown-custom-media': true,
                    'rasm/no-unknown-functions': true,
                },
            },
        });

        expect(invalidResult.results[0]?.warnings.map(({ rule }) => rule).toSorted()).toStrictEqual(['rasm/no-unknown-custom-media', 'rasm/no-unknown-custom-properties', 'rasm/no-unknown-functions']);
    });

    it('merges symbols across multiple referenceFiles without dropping definitions', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'rasm-stylelint-multi-'));
        const themeA = join(scratch.path, 'tokens.ts');
        const themeB = join(scratch.path, 'media.ts');
        writeFileSync(themeA, 'export default {};\n', 'utf-8');
        writeFileSync(themeB, 'export default {};\n', 'utf-8');

        const refA = themeReference(themeA, () => Promise.resolve('@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }'));
        const refB = themeReference(themeB, () => Promise.resolve('@custom-media --wide (width >= 60rem); @function --double(--n <number>) { result: calc(var(--n) * 2); }'));

        const result = await stylelint.lint({
            code: '@layer components { @media (--wide) { .card { color: var(--brand); z-index: --double(2); } } }',
            config: {
                plugins: [...plugins],
                referenceFiles: [refA, refB],
                rules: {
                    'rasm/no-unknown-custom-properties': true,
                    'rasm/no-unknown-custom-media': true,
                    'rasm/no-unknown-functions': true,
                },
            },
        });

        expect(result.results[0]?.warnings).toStrictEqual([]);
    });

    it('propagates render rejection to stylelint.lint', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'rasm-stylelint-fail-'));
        const brokenTheme = join(scratch.path, 'broken.ts');
        writeFileSync(brokenTheme, 'export default {};\n', 'utf-8');

        const reference = themeReference(brokenTheme, () => Promise.reject(new Error('theme render failed')));

        await expect(
            stylelint.lint({
                code: '@layer components { .card { color: currentcolor; } }',
                config: {
                    plugins: [...plugins],
                    referenceFiles: [reference],
                    rules: { 'rasm/no-unknown-custom-properties': true },
                },
            }),
        ).rejects.toThrow('theme render failed');
    });

    it('evicts rejected render promises so a subsequent lint retries cleanly', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'rasm-stylelint-retry-'));
        const transientTheme = join(scratch.path, 'transient.ts');
        writeFileSync(transientTheme, 'export default {};\n', 'utf-8');

        const render = vi.fn<(file: string) => Promise<string>>().mockRejectedValueOnce(new Error('transient render error')).mockResolvedValueOnce('@layer tokens { :root { --recovered: oklch(50% 0.15 260deg); } }');
        const config = {
            plugins: [...plugins],
            referenceFiles: [themeReference(transientTheme, render)],
            rules: { 'rasm/no-unknown-custom-properties': true },
        };

        await expect(stylelint.lint({ code: '@layer components { .card { color: var(--recovered); } }', config })).rejects.toThrow('transient render error');

        const recovered = await stylelint.lint({ code: '@layer components { .card { color: var(--recovered); } }', config });

        expect(recovered.results[0]?.warnings).toStrictEqual([]);
        expect(render).toHaveBeenCalledTimes(2);
    });

    it('runs render once across three Once runs on different virtual targets', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'rasm-stylelint-once-'));
        const virtualTheme = join(scratch.path, 'theme.config.ts');
        writeFileSync(virtualTheme, 'export default {};\n', 'utf-8');

        const render = vi.fn<(file: string) => Promise<string>>(() => Promise.resolve('@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }'));
        const config = {
            plugins: [...plugins],
            referenceFiles: [themeReference(virtualTheme, render)],
            rules: { 'rasm/no-unknown-custom-properties': true },
        };

        const results = await Promise.all([
            stylelint.lint({ code: '@layer components { .a { color: var(--brand); } }', codeFilename: join(scratch.path, 'a.css'), config }),
            stylelint.lint({ code: '@layer components { .b { color: var(--brand); } }', codeFilename: join(scratch.path, 'b.css'), config }),
            stylelint.lint({ code: '@layer components { .c { color: var(--brand); } }', codeFilename: join(scratch.path, 'c.css'), config }),
        ]);

        expect(results).toHaveLength(3);
        expect(results.map((entry) => entry.results[0]?.warnings)).toStrictEqual([[], [], []]);
        expect(render).toHaveBeenCalledOnce();
    });
});
