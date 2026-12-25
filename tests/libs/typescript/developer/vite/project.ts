import { mkdtempDisposableSync } from 'node:fs';
import { mkdir, realpath, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { Record } from 'effect';
import { build, type InlineConfig, mergeConfig } from 'vite';
import { assert, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = it.extend('project', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'vite-'));
    onCleanup(() => folder.remove());
    const top = await realpath(folder.path);
    const root = join(top, 'packages', 'page');
    const add = (files: Record.ReadonlyRecord<string, string | Uint8Array>) =>
        Promise.all(
            Record.toEntries(files).map(async ([name, content]) => {
                await mkdir(dirname(join(root, name)), { recursive: true });
                await writeFile(join(root, name), content);
            }),
        );
    await add({ '../../pnpm-workspace.yaml': 'packages: [packages/*]', 'package.json': '{"name":"page","type":"module"}' });
    return {
        top,
        root,
        add,
        bundle: async (files: Record.ReadonlyRecord<string, string | Uint8Array>, config: InlineConfig) => {
            await add(files);
            const result = await build(mergeConfig({ configFile: false, root, logLevel: 'silent', build: { write: false, rolldownOptions: { input: join(root, 'entry.js') } } } satisfies InlineConfig, config));
            assert('output' in result);
            return result.output;
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
