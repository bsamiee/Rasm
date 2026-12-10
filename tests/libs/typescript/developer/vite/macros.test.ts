import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { mkdir, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { macros } from '@rasm/vite/macros';
import { Schema } from 'effect';
import { build } from 'vite';
import { assert, expect, it, vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const Receipt = Schema.fromJsonString(Schema.Struct({ count: Schema.Int, label: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { extension: 'js', attribute: "type: 'macro'" },
    { extension: 'mts', attribute: '"type": "macro"' },
    { extension: 'tsx', attribute: "'type' : 'macro'" },
])('evaluates macros in .$extension with $attribute and embeds their return value without runtime imports', async ({ extension, attribute }) => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-macros-'));
    const entry = join(folder.path, `entry.${extension}`);
    await Promise.all([
        writeFile(join(folder.path, 'package.json'), '{"type":"module"}'),
        writeFile(join(folder.path, 'macro.mjs'), 'export const label = new URL(import.meta.url).pathname.split("/").at(-1); export function twice(value) { return value * 2; }'),
        writeFile(entry, `import { label, twice } from './macro.mjs' with { ${attribute} }; console.log(JSON.stringify({ count: twice(19), label }));`),
    ]);
    const result = await build({ configFile: false, root: folder.path, logLevel: 'silent', plugins: [macros()], build: { write: false, rolldownOptions: { input: entry, output: { entryFileNames: 'receipt.mjs' } } } });

    assert('output' in result);

    expect(result.output.map((file) => file.fileName)).toStrictEqual(['receipt.mjs']);

    await mkdir(join(folder.path, 'runtime'));
    await writeFile(join(folder.path, 'runtime', 'receipt.mjs'), result.output[0].code);
    const stdout = execFileSync(execPath, [join(folder.path, 'runtime', 'receipt.mjs')], { encoding: 'utf-8' });

    expect(Schema.decodeSync(Receipt)(stdout)).toStrictEqual({ count: 38, label: 'macro.mjs' });
});

it('does not initialize the macro runner for ordinary imports or code without attributes', async () => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-macros-'));
    const entry = join(folder.path, 'entry.js');
    const init = vi.fn<() => void>();
    const resolve = vi.fn<() => string>(() => 'unused');
    const load = vi.fn<() => { readonly label: string }>(() => ({ label: 'wrong' }));
    await Promise.all([writeFile(join(folder.path, 'module.js'), 'export const label = "ordinary";'), writeFile(entry, 'import { label } from "./module.js"; console.log(JSON.stringify({ count: 17, label }));')]);
    await build({ configFile: false, root: folder.path, logLevel: 'silent', plugins: [macros({ runner: { init, resolve, import: load } })], build: { rolldownOptions: { input: entry, output: { entryFileNames: 'receipt.mjs' } } } });

    expect(Schema.decodeSync(Receipt)(execFileSync(execPath, [join(folder.path, 'dist', 'receipt.mjs')], { encoding: 'utf-8' }))).toStrictEqual({ count: 17, label: 'ordinary' });
    expect([init.mock.calls, resolve.mock.calls, load.mock.calls]).toStrictEqual([[], [], []]);
});
