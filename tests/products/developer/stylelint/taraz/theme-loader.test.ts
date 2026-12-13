import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { themeReference } from 'stylelint-taraz/theme-loader';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz/theme-loader', () => {
    it('makes generated registrations and symbols available to native and Taraz rules', async () => {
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
                plugins: [...taraz.plugins],
                referenceFiles: [reference],
                rules: {
                    'no-unknown-custom-media': true,
                    'no-unknown-custom-properties': true,
                    'value-type-custom-property-required-list': [['color', 'easing-function']],
                    'declaration-property-value-no-unknown': true,
                    'taraz/no-unknown-references': true,
                    'taraz/require-typed-property': true,
                },
            },
        });

        expect(result.results[0]?.warnings.map(({ text }) => text)).toStrictEqual(['Unexpected unknown custom function "--unavailable()" (taraz/no-unknown-references)']);
    });

    it('renders each resolved theme file and merges its symbols', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-multi-'));
        writeFileSync(join(scratch.path, 'tokens.theme'), '@layer tokens { :root { --brand: oklch(50% 0.15 260deg); } }', 'utf-8');
        writeFileSync(join(scratch.path, 'media.theme'), '@custom-media --wide (width >= 60rem); @function --double(--n <number>) { result: calc(var(--n) * 2); }', 'utf-8');

        const result = await stylelint.lint({
            code: '@layer components { @media (--wide) { .card { color: var(--brand); z-index: --double(2); opacity: var(--unavailable); } } }',
            config: {
                plugins: [...taraz.plugins],
                referenceFiles: [themeReference(join(scratch.path, '*.theme'), (file) => readFile(file, 'utf-8'))],
                rules: { 'taraz/no-unknown-references': true },
            },
        });

        expect(result.results[0]?.warnings.map(({ text }) => text)).toStrictEqual(['Unexpected unknown custom property "--unavailable" (taraz/no-unknown-references)']);
    });

    it('checks a signature once when its own sheet is a reference', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-'));
        const sheet = join(scratch.path, 'function.css');
        writeFileSync(sheet, '@function --step(--length <length>) { result: var(--length); } .a { width: --step(red); }', 'utf-8');

        const result = await stylelint.lint({
            files: [sheet],
            config: { plugins: [...taraz.plugins], referenceFiles: [sheet], rules: { 'taraz/no-unknown-references': true } },
        });

        expect(result.results[0]?.warnings.map(({ text }) => text)).toStrictEqual(['Argument "--length" in "--step()" does not match "<length>" (taraz/no-unknown-references)']);
    });

    it('checks custom media cycles across reference files without assuming their cascade order', async () => {
        using scratch = mkdtempDisposableSync(join(tmpdir(), 'stylelint-taraz-'));
        const reference = join(scratch.path, 'media.css');
        writeFileSync(reference, '@custom-media --b (--a); @custom-media --c (--d); @custom-media --d (--c);', 'utf-8');

        const result = await stylelint.lint({
            code: '@custom-media --a (--b); @custom-media --c true;',
            config: { plugins: [...taraz.plugins], referenceFiles: [reference], rules: { 'taraz/no-unknown-references': true } },
        });

        expect(result.results[0]?.warnings.map(({ text }) => text)).toStrictEqual(['Custom media query "--a" participates in a circular definition (taraz/no-unknown-references)']);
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
});
