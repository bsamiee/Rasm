import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { copyFile, mkdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { extname, join } from 'node:path';
import { execPath } from 'node:process';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Schema } from 'effect';
import { build } from 'vite';
import { assert, expect, it as base } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const SeaConfig = Schema.fromJsonString(Schema.Struct({ main: Schema.String, mainFormat: Schema.String, output: Schema.String, useVfs: Schema.Boolean, vfsArchive: Schema.String, execArgv: Schema.Array(Schema.String), execArgvExtension: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = base.extend('workspace', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-sea-'));
    onCleanup(() => folder.remove());
    await mkdir(join(folder.path, 'assets'));
    await Promise.all([
        writeFile(join(folder.path, 'package.json'), '{"name":"fixture-cli","type":"module"}'),
        writeFile(join(folder.path, 'main.js'), "import { readFileSync } from 'node:fs'; import { join } from 'node:path'; console.log(readFileSync(join(import.meta.dirname, 'assets/message.txt'), 'utf8'), readFileSync(join(import.meta.dirname, 'assets/icon[2].bin')).toString('hex'));"),
        writeFile(join(folder.path, 'assets', 'message.txt'), 'a packaged message'),
        writeFile(join(folder.path, 'assets', 'icon[2].bin'), Uint8Array.of(0, 128, 255)),
        writeFile(join(folder.path, 'assets', 'icon2.bin'), Uint8Array.of(1, 2)),
        writeFile(join(folder.path, 'assets', 'unreferenced.txt'), 'not part of the executable'),
    ]);
    return folder.path;
});

it('creates a VFS ZIP containing the bundle, sourcemap and referenced resource bytes only, with a matching module-mode SEA configuration', async ({ workspace }) => {
    const result = await build({ configFile: false, root: workspace, logLevel: 'silent', plugins: [singleExecutable('main.js', 'greeting')], build: { write: false } });

    assert('output' in result);
    const assets = result.output.filter((file) => file.type === 'asset');
    const content = (name: string) => {
        const file = assets.find(({ fileName }) => fileName === name);
        assert.isDefined(file);
        return file.source;
    };
    const config = Schema.decodeUnknownSync(SeaConfig)(content('sea.json'));

    expect(config).toStrictEqual({
        main: 'main.mjs',
        mainFormat: 'module',
        output: `greeting${extname(execPath)}`,
        useVfs: true,
        vfsArchive: 'greeting.zip',
        execArgv: ['--disable-warning=ExperimentalWarning', '--report-compact', '--report-exclude-env', '--report-filename=stderr', '--report-on-fatalerror', '--report-uncaught-exception'],
        execArgvExtension: 'none',
    });

    const archive = join(workspace, config.vfsArchive);
    await writeFile(archive, content(config.vfsArchive));

    expect(execFileSync('unzip', ['-Z1', archive], { encoding: 'utf-8' }).trim().split('\n').toSorted()).toStrictEqual(['assets/icon[2].bin', 'assets/message.txt', 'greeting.mjs', 'greeting.mjs.map']);
    expect(execFileSync('unzip', ['-p', archive, 'assets/message.txt'], { encoding: 'utf-8' })).toBe('a packaged message');
    expect(execFileSync('unzip', ['-p', archive, 'greeting.mjs'], { encoding: 'utf-8' })).toBe(result.output[0].code);
    expect(content(config.main)).toContain('await import("./greeting.mjs")');
});

it('builds an executable that reads its packaged resource without the source project', async ({ workspace }) => {
    await build({ configFile: false, root: workspace, logLevel: 'silent', plugins: [singleExecutable('main.js', 'greeting')] });
    using isolated = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-sea-run-'));
    const executable = `greeting${extname(execPath)}`;
    await copyFile(join(workspace, 'dist', executable), join(isolated.path, executable));
    await rm(join(workspace, 'assets'), { recursive: true });
    await rm(join(workspace, 'main.js'));

    expect(execFileSync(join(isolated.path, executable), { cwd: isolated.path, encoding: 'utf-8', env: { NODE_COMPILE_CACHE: join(isolated.path, 'compile-cache') }, timeout: 15_000 }).trim()).toBe('a packaged message 0080ff');
}, 90_000);
