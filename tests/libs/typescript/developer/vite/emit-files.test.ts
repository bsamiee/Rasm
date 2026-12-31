import { Buffer } from 'node:buffer';
import { pathToFileURL } from 'node:url';
import { emitFiles } from '@rasm/vite/emit-files';
import { Effect, Record } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { createServer, type InlineConfig } from 'vite';
import { assert, expect } from 'vitest';
import { test } from '#/project';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('assets', async ({ project: { root, add, bundle } }, { onCleanup }) => {
    await add({ 'entry.js': 'console.log(1);', 'files/nested/folder.icc/inner.txt': 'inner', 'files/nested/profile.icc': Uint8Array.of(0, 255, 128, 10), 'files/nested/unselected.txt': 'unselected', 'files/labels.txt': 'ink', 'fonts/titles.woff2': 'titles' });
    return {
        emitted: (config: InlineConfig) =>
            bundle({}, config).then((output) =>
                Record.fromIterableWith(
                    output.filter((file) => file.type === 'asset'),
                    ({ fileName, source }) => [fileName, Buffer.from(source).toString('hex')],
                ),
            ),
        serve: async (config: InlineConfig) => {
            const server = await createServer({ configFile: false, root, logLevel: 'silent', server: { host: '127.0.0.1', port: 0, watch: null }, ...config });
            onCleanup(() => server.close());
            await server.listen();
            const endpoint = server.resolvedUrls?.local[0];
            assert.isDefined(endpoint);
            return (paths: readonly string[]) =>
                Effect.forEach(paths, (path) => HttpClient.get(new URL(path, endpoint)).pipe(Effect.flatMap(({ status, headers, text }) => Effect.map(text, (body) => ({ path, status, type: headers['content-type'], cache: headers['cache-control'], body }))))).pipe(
                    Effect.provide(FetchHttpClient.layer),
                    Effect.runPromise,
                );
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [BUILD]

it.for([
    { environment: 'client', ssr: false, expected: { 'download/labels.txt': '696e6b', 'download/nested/profile.icc': '00ff800a' } },
    { environment: 'server', ssr: true, expected: {} },
])('writes $expected, byte for byte, in a $environment build', async ({ ssr, expected }, { project: { root }, assets: { emitted } }) => {
    const plugin = emitFiles({ files: { root: pathToFileURL(`${root}/files/`), include: ['nested/**/*.icc', 'labels.txt'], dest: 'download' } });

    await expect(emitted({ plugins: [plugin], build: { ssr } })).resolves.toStrictEqual(expected);
});

it('writes selections of several folders, found from the project, into one destination', async ({ assets: { emitted } }) => {
    const plugin = emitFiles({ files: (root) => Effect.succeed([{ root: `${root}/fonts`, include: ['*'], dest: 'download' }, { root: 'files', include: ['*.txt', '!drafts/**'], dest: 'download' }, { include: ['fonts/*'] }]) });

    await expect(emitted({ plugins: [plugin] })).resolves.toStrictEqual({ 'download/titles.woff2': '7469746c6573', 'download/labels.txt': '696e6b', 'fonts/titles.woff2': '7469746c6573' });
});

it.for([
    { missing: 'one pattern of a selection whose other pattern matches', root: 'files', include: ['labels.txt', 'names.txt'], unmatched: 'names.txt' },
    { missing: 'an absent folder', root: 'profiles', include: ['*.icc'], unmatched: '*.icc' },
])('fails a build over $missing', async ({ root, include, unmatched }, { project: { root: project }, assets: { emitted } }) => {
    await expect(emitted({ plugins: [emitFiles({ files: [{ include: ['fonts/*'] }, { root, include }] })] })).rejects.toThrow(`no file under ${project}/${root} matches ["${unmatched}"]`);
});

// --- [SERVER]

it('serves the selected files alone under the base and destination, uncached and with their MIME types', async ({ project: { root, add }, assets: { serve } }) => {
    const mimeTypes = { icc: 'application/vnd.iccprofile' };
    await add({ 'index.html': '<title>Colors</title>' });
    const get = await serve({ base: '/application/', plugins: [emitFiles({ files: { root: pathToFileURL(`${root}/files/`), include: ['nested/**/*.icc', 'labels.txt'], dest: 'download' }, mimeTypes })] });

    await expect(get(['download/nested/profile.icc', 'download/labels.txt?v=1', 'download/nested/folder.icc', 'download/nested/unselected.txt', 'download/absent.txt', 'download/..%2Fentry.js', 'download/labels%ZZ.txt'])).resolves.toMatchObject([
        { status: 200, type: mimeTypes.icc, cache: 'no-cache' },
        { status: 200, cache: 'no-cache', body: 'ink' },
        { status: 404 },
        { status: 404 },
        { status: 404 },
        { status: 404 },
        { status: 404 },
    ]);
});

it('serves the files of every selection beside the pages of the project', async ({ project: { add }, assets: { serve } }) => {
    await add({ 'index.html': '<title>Colors</title>' });
    const get = await serve({
        plugins: [
            emitFiles({
                files: [
                    { root: 'files', include: ['*.txt'] },
                    { root: 'files', include: ['*.txt'], dest: 'download' },
                    { root: 'fonts', include: ['*'], dest: 'download' },
                ],
            }),
        ],
    });
    const [page, ...files] = await get(['', 'labels.txt', 'download/labels.txt', 'download/titles.woff2']);

    expect(page?.body).toContain('<title>Colors</title>');
    expect(files).toMatchObject([{ body: 'ink' }, { body: 'ink' }, { body: 'titles' }]);
});

it('leaves the import of a selected file to Vite, and serves the file itself', async ({ project: { add }, assets: { serve } }) => {
    await add({ 'inks.json': '{"cyan":100}' });
    const get = await serve({ plugins: [emitFiles({ files: { include: ['inks.json'] } })] });
    const [module, file] = await get(['inks.json?import', 'inks.json']);

    expect(module?.type).toBe('text/javascript');
    expect(file).toMatchObject({ status: 200, body: '{"cyan":100}' });
});

it('serves a file added after the server started', async ({ project: { add }, assets: { serve } }) => {
    const get = await serve({ plugins: [emitFiles({ files: { root: 'files', include: ['*.txt'] } })] });
    await add({ 'files/late.txt': 'late' });

    await expect(get(['late.txt'])).resolves.toMatchObject([{ status: 200, body: 'late' }]);
});
