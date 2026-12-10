import { mkdtempDisposableSync } from 'node:fs';
import { mkdir, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { emitFiles } from '@rasm/vite/emit-files';
import { Effect, Record } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { build, createServer, type Plugin } from 'vite';
import { assert, expect, it as base } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINARY = Uint8Array.of(0, 255, 128, 10);
const INCLUDE = ['nested/**/*.icc', 'labels.txt'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const bytes = (source: string | Uint8Array) => Array.from(typeof source === 'string' ? new TextEncoder().encode(source) : source);

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = base.extend('workspace', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-assets-'));
    onCleanup(() => folder.remove());
    const root = join(folder.path, 'files');
    await mkdir(join(root, 'nested', 'empty.icc'), { recursive: true });
    await Promise.all([writeFile(join(folder.path, 'entry.js'), 'console.log(37);'), writeFile(join(root, 'nested', 'profile.icc'), BINARY), writeFile(join(root, 'nested', 'ignored.txt'), 'not selected'), writeFile(join(root, 'labels.txt'), 'ink\n')]);
    return { root, project: folder.path, entry: join(folder.path, 'entry.js'), url: pathToFileURL(`${root}/`) };
});

it('emits only matched files, retaining their relative names and original source bytes with no destination', async ({ workspace: { root, project, entry } }) => {
    expect.assertions(2);

    const emitter: Plugin = {
        name: 'fixture-emitter',
        async generateBundle() {
            const emitted = await emitFiles(this, { root, include: INCLUDE }).pipe(Effect.provide(layer), Effect.runPromise);

            expect(Record.fromEntries(emitted.map(({ fileName, originalFileName, source }) => [fileName, { originalFileName, bytes: bytes(source) }]))).toStrictEqual({
                'labels.txt': { originalFileName: join(root, 'labels.txt'), bytes: [105, 110, 107, 10] },
                'nested/profile.icc': { originalFileName: join(root, 'nested', 'profile.icc'), bytes: [0, 255, 128, 10] },
            });
        },
    };
    const output = await build({ configFile: false, root: project, logLevel: 'silent', plugins: [emitter], build: { write: false, rolldownOptions: { input: entry } } });

    assert('output' in output);

    expect(Record.fromEntries(output.output.filter((file) => file.type === 'asset').map(({ fileName, source }) => [fileName, bytes(source)]))).toStrictEqual({
        'labels.txt': [105, 110, 107, 10],
        'nested/profile.icc': [0, 255, 128, 10],
    });
});

it.for([
    { consumer: 'client', ssr: false, expected: ['download/labels.txt', 'download/nested/profile.icc'] },
    { consumer: 'server', ssr: true, expected: [] },
])('emits destination assets only for the client environment ($consumer)', async ({ ssr, expected }, { workspace: { project, entry, url } }) => {
    const output = await build({ configFile: false, root: project, logLevel: 'silent', plugins: [emitFiles.plugin({ root: url, include: INCLUDE, dest: 'download' })], build: { ssr, write: false, rolldownOptions: { input: entry } } });

    assert('output' in output);

    expect(
        output.output
            .filter((file) => file.type === 'asset')
            .map(({ fileName }) => fileName)
            .toSorted(),
    ).toStrictEqual(expected);
});

it('serves selected assets beneath the configured base and destination with their MIME type and no-cache policy', async ({ workspace: { project, url }, onTestFinished }) => {
    const server = await createServer({ configFile: false, root: project, base: '/application/', logLevel: 'silent', plugins: [emitFiles.plugin({ root: url, include: INCLUDE, dest: 'download', mimeTypes: { icc: 'application/vnd.iccprofile' } })], server: { host: '127.0.0.1', port: 0, watch: null } });
    onTestFinished(() => server.close());
    await server.listen();
    const endpoint = server.resolvedUrls?.local[0];
    assert.isDefined(endpoint);
    const request = (name: string) => HttpClient.get(new URL(`download/${name}`, endpoint)).pipe(Effect.flatMap((response) => Effect.map(response.arrayBuffer, (buffer) => ({ status: response.status, headers: response.headers, body: new Uint8Array(buffer) }))));
    const { profile, label, ignored, absent } = await Effect.all({ profile: request('nested/profile.icc'), label: request('labels.txt'), ignored: request('nested/ignored.txt'), absent: request('missing.txt') }).pipe(Effect.provide(FetchHttpClient.layer), Effect.runPromise);

    expect([profile.status, profile.headers['content-type'], profile.headers['cache-control'], profile.body]).toStrictEqual([200, 'application/vnd.iccprofile', 'no-cache', BINARY]);
    expect([label.status, new TextDecoder().decode(label.body)]).toStrictEqual([200, 'ink\n']);
    expect([ignored.status, absent.status]).toStrictEqual([404, 404]);
});
