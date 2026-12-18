import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import stylelint from 'stylelint';
import plugin from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(themeReference, () => {
    it('makes generated registrations and symbols available to native and plugin rules', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-theme-'));
        const virtualTheme = join(scratch.path, 'theme.config.ts');
        writeFileSync(virtualTheme, 'export default {};\n', 'utf-8');

        const generatedCss = [
            '@custom-media --compact (width < 40rem);',
            '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 0.5rem); }',
            '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
            '@layer tokens { :root { --color-ink: oklch(24% 0.02 260deg); --ease-out: cubic-bezier(0.2, 0, 0, 1); --space-s: 0.5rem; } }',
        ].join('\n');

        const reference = themeReference(virtualTheme, () => Promise.resolve(generatedCss));

        const result = await stylelint.lint({
            code: `@layer components {
                @media (--compact) {
                    .card {
                        color: var(--color-ink);
                        padding: var(--space-s);
                        --step-gap: --step(2);
                        --unknown-gap: --unavailable();
                        transition: --progress 200ms var(--ease-out);
                    }
                }
            }`,
            config: {
                plugins: [...plugin.plugins],
                referenceFiles: [reference],
                rules: { 'no-unknown-custom-media': true, 'no-unknown-custom-properties': true, 'value-type-custom-property-required-list': [['color', 'easing-function']], 'declaration-property-value-no-unknown': true, 'taraz/no-unknown-references': true, 'taraz/require-typed-property': true },
            },
        });

        const warnings = result.results.flatMap(({ warnings: entries }) => entries);

        expect(warnings.map(({ rule }) => rule)).toStrictEqual(['taraz/no-unknown-references']);
        expect(warnings[0]?.text).toContain('--unavailable()');
    });

    it('renders each resolved theme file matching a glob and merges its symbols', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-theme-multi-'));
        writeFileSync(join(scratch.path, 'tokens.theme'), '@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }', 'utf-8');
        writeFileSync(join(scratch.path, 'media.theme'), '@custom-media --wide (width >= 60rem); @function --double(--n <number>) { result: calc(var(--n) * 2); }', 'utf-8');

        const result = await stylelint.lint({
            code: '@layer components { @media (--wide) { .card { color: var(--brand); z-index: --double(2); opacity: var(--unavailable); } } }',
            config: { plugins: [...plugin.plugins], referenceFiles: [themeReference(join(scratch.path, '*.theme'), (file) => readFile(file, 'utf-8'))], rules: { 'taraz/no-unknown-references': true } },
        });

        const warnings = result.results.flatMap(({ warnings: entries }) => entries);

        expect(warnings.map(({ rule }) => rule)).toStrictEqual(['taraz/no-unknown-references']);
        expect(warnings[0]?.text).toContain('--unavailable');
    });

    it('propagates render rejection to stylelint.lint', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-theme-fail-'));
        const brokenTheme = join(scratch.path, 'broken.ts');
        writeFileSync(brokenTheme, 'export default {};\n', 'utf-8');

        const reference = themeReference(brokenTheme, () => Promise.reject(new Error('theme render failed')));

        await expect(stylelint.lint({ code: '@layer components { .card { color: currentcolor; } }', config: { plugins: [...plugin.plugins], referenceFiles: [reference], rules: { 'taraz/no-unknown-references': true } } })).rejects.toThrow('theme render failed');
    });
});
