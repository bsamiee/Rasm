import { rm } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { macros } from '@rasm/vite/macros';
import { expect } from 'vitest';
import { test } from '#/project';

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { extension: 'js', clause: " with { type: 'macro' }", options: undefined, module: 'macro.mjs' },
    { extension: 'mts', clause: ' with { "type": "macro" }', options: undefined, module: 'macro.mjs' },
    { extension: 'tsx', clause: " with { 'type' : 'macro' }", options: undefined, module: 'macro.mjs' },
    { extension: 'js', clause: " with { macro: 'build-time' }", options: { attrs: { macro: 'build-time' } }, module: 'macro.mjs' },
    { extension: 'js', clause: '', options: undefined, module: 'bundle.mjs' },
])('evaluates what .$extension imports$clause in $module', async ({ extension, clause, options, module }, { project: { root, bundle } }) => {
    const files = { 'macro.mjs': 'const module = new URL(import.meta.url).pathname.split("/").at(-1); export const evaluated = (value) => `${value * 2} in ${module}`;', [`entry.${extension}`]: `import { evaluated } from './macro.mjs'${clause}; export const values = [evaluated(19), evaluated(-7)];` };
    await bundle(files, { plugins: [macros(options)], build: { write: true, rolldownOptions: { input: join(root, `entry.${extension}`), preserveEntrySignatures: 'exports-only', output: { entryFileNames: 'bundle.mjs' } } } });
    await rm(join(root, 'macro.mjs'));

    await expect(import(pathToFileURL(join(root, 'dist', 'bundle.mjs')).href)).resolves.toMatchObject({ values: [`38 in ${module}`, `-14 in ${module}`] });
});
