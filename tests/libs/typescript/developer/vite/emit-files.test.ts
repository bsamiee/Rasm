import { mkdtempDisposableSync } from 'node:fs';
import { glob, mkdir, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { emitFiles } from '@rasm/vite/emit-files';
import { Effect } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { build, createServer } from 'vite';
import { assert, expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = it.extend('project', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-emit-files-'));
    onCleanup(() => folder.remove());
    const files = join(folder.path, 'files');
    await mkdir(join(files, 'nested', 'folder.icc'), { recursive: true });
    await Promise.all([writeFile(join(folder.path, 'entry.js'), 'console.log(1);'), writeFile(join(files, 'nested', 'profile.icc'), Uint8Array.of(0, 255, 128, 10)), writeFile(join(files, 'nested', 'unselected.txt'), 'unselected'), writeFile(join(files, 'labels.txt'), 'ink')]);
    return { root: folder.path, plugin: emitFiles.plugin({ root: pathToFileURL(`${files}/`), include: ['nested/**/*.icc', 'labels.txt'], dest: 'download', mimeTypes: { icc: 'application/vnd.iccprofile' } }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    {
        environment: 'client',
        ssr: false,
        emitted: [
            ['download/labels.txt', '696e6b'],
            ['download/nested/profile.icc', '00ff800a'],
        ],
    },
    { environment: 'server', ssr: true, emitted: [] },
])('writes $emitted.length selected files, byte for byte, in a $environment build', async ({ ssr, emitted }, { project: { root, plugin } }) => {
    await build({ configFile: false, root, logLevel: 'silent', plugins: [plugin], build: { ssr, rolldownOptions: { input: join(root, 'entry.js') } } });
    const dist = join(root, 'dist');
    const paths = await Array.fromAsync(glob('download/**/*.*', { cwd: dist }));

    await expect(Promise.all(paths.toSorted().map(async (path) => [path, await readFile(join(dist, path), 'hex')]))).resolves.toStrictEqual(emitted);
});

test('serves the selected files alone under the base and destination, uncached and with their MIME types', async ({ project: { root, plugin }, onTestFinished }) => {
    const server = await createServer({ configFile: false, root, base: '/application/', logLevel: 'silent', plugins: [plugin], server: { host: '127.0.0.1', port: 0, watch: null } });
    onTestFinished(() => server.close());
    await server.listen();
    const endpoint = server.resolvedUrls?.local[0];
    assert.isDefined(endpoint);
    const responses = await Effect.forEach(['nested/profile.icc', 'labels.txt', 'nested/unselected.txt', 'absent.txt', '..%2Fentry.js', 'labels%ZZ.txt'], (path) =>
        HttpClient.get(new URL(`download/${path}`, endpoint)).pipe(Effect.flatMap(({ status, headers, arrayBuffer }) => Effect.map(arrayBuffer, (body) => ({ path, status, type: headers['content-type'], cache: headers['cache-control'], body: new Uint8Array(body).toHex() })))),
    ).pipe(Effect.provide(FetchHttpClient.layer), Effect.runPromise);

    expect(responses).toMatchObject([
        { path: 'nested/profile.icc', status: 200, type: 'application/vnd.iccprofile', cache: 'no-cache', body: '00ff800a' },
        { path: 'labels.txt', status: 200, cache: 'no-cache', body: '696e6b' },
        { path: 'nested/unselected.txt', status: 404 },
        { path: 'absent.txt', status: 404 },
        { path: '..%2Fentry.js', status: 404 },
        { path: 'labels%ZZ.txt', status: 404 },
    ]);
});
