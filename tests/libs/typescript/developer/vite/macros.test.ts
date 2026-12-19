import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { macros } from '@rasm/vite/macros';
import { build } from 'vite';
import { expect, it } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { extension: 'js', clause: " with { type: 'macro' }", options: undefined, module: 'macro.mjs' },
    { extension: 'mts', clause: ' with { "type": "macro" }', options: undefined, module: 'macro.mjs' },
    { extension: 'tsx', clause: " with { 'type' : 'macro' }", options: undefined, module: 'macro.mjs' },
    { extension: 'js', clause: " with { macro: 'build-time' }", options: { attrs: { macro: 'build-time' } }, module: 'macro.mjs' },
    { extension: 'js', clause: '', options: undefined, module: 'bundle.mjs' },
])('evaluates what .$extension imports$clause in $module', async ({ extension, clause, options, module }) => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-macros-'));
    const entry = join(folder.path, `entry.${extension}`);
    const macro = join(folder.path, 'macro.mjs');
    await Promise.all([
        writeFile(join(folder.path, 'package.json'), '{"type":"module"}'),
        writeFile(macro, 'const module = new URL(import.meta.url).pathname.split("/").at(-1); export const evaluated = (value) => `${value * 2} in ${module}`;'),
        writeFile(entry, `import { evaluated } from './macro.mjs'${clause}; console.log(evaluated(19), evaluated(-7));`),
    ]);
    await build({ configFile: false, root: folder.path, logLevel: 'silent', plugins: [macros(options)], build: { rolldownOptions: { input: entry, output: { entryFileNames: 'bundle.mjs' } } } });
    await rm(macro);

    expect(execFileSync(execPath, [join(folder.path, 'dist', 'bundle.mjs')], { encoding: 'utf-8' }).trim()).toBe(`38 in ${module} -14 in ${module}`);
});
