import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { copyFile, mkdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { extname, join } from 'node:path';
import { execPath } from 'node:process';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Effect, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { build } from 'vite';
import { assert, expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const test = it.extend('project', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-single-executable-'));
    onCleanup(() => folder.remove());
    await mkdir(join(folder.path, 'assets'));
    await Promise.all([
        writeFile(join(folder.path, 'package.json'), '{"name":"greeting","type":"module"}'),
        writeFile(join(folder.path, 'main.js'), "import { readFileSync } from 'node:fs'; import { join } from 'node:path'; console.log(readFileSync(join(import.meta.dirname, 'assets/message.txt'), 'utf8'), readFileSync(join(import.meta.dirname, 'assets/icon[2].bin')).toString('hex'));"),
        writeFile(join(folder.path, 'assets', 'message.txt'), 'a packaged message'),
        writeFile(join(folder.path, 'assets', 'icon[2].bin'), Uint8Array.of(0, 128, 255)),
        writeFile(join(folder.path, 'assets', 'icon2.bin'), Uint8Array.of(1, 2)),
        writeFile(join(folder.path, 'assets', 'unreferenced.txt'), 'not packaged'),
    ]);
    return folder.path;
});

// --- [TESTS] ---------------------------------------------------------------------------

test('archives the source map and the files the entry reads beside it, and no other', async ({ project }) => {
    const built = await build({ configFile: false, root: project, logLevel: 'silent', plugins: [singleExecutable('main.js', 'greeting')], build: { write: false } });
    assert('output' in built);
    const archive = built.output.find(({ fileName }) => fileName === 'greeting.zip');
    assert(archive?.type === 'asset');
    assert(typeof archive.source !== 'string');
    const paths = await Stream.make(archive.source).pipe(
        Stream.pipeThroughChannel(Zip.decode()),
        Stream.map(({ header }) => header.path),
        Stream.runCollect,
        Effect.runPromise,
    );

    expect(paths.toSorted()).toStrictEqual(['assets/icon[2].bin', 'assets/message.txt', 'greeting.mjs.map']);
});

test('builds an executable that reads its packaged files far from the project', { timeout: 90_000 }, async ({ project }) => {
    const executable = `greeting${extname(execPath)}`;
    await build({ configFile: false, root: project, logLevel: 'silent', plugins: [singleExecutable('main.js', 'greeting')] });
    using elsewhere = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-single-executable-'));
    await copyFile(join(project, 'dist', executable), join(elsewhere.path, executable));
    await Promise.all([rm(join(project, 'assets'), { recursive: true }), rm(join(project, 'main.js'))]);

    expect(execFileSync(join(elsewhere.path, executable), { cwd: elsewhere.path, encoding: 'utf-8', timeout: 15_000 }).trim()).toBe('a packaged message 0080ff');
});
