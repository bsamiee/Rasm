import { basename } from 'node:path';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, makeMethods } from '@effect/vitest';
import blender from '@rasm/nx-blender';
import { attach } from '@rasm/nx/executors/attach/executor';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Context, Effect, Layer, Queue, Schema } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, Multipart } from 'effect/http';
import { onTestFinished, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const machine = vi.hoisted((): { platform?: NodeJS.Platform; arch?: NodeJS.Architecture } => ({}));

vi.mock(import('node:process'), async (actual) => {
    const process = await actual();
    return Object.defineProperties({ ...process }, { platform: { enumerable: true, get: () => machine.platform ?? process.platform }, arch: { enumerable: true, get: () => machine.arch ?? process.arch } });
});

const it = makeMethods(Workspace.it.extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined)));

const manifest = (version: string, extra = '') => `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "${version}"\nname = "Marker Tools"\ntagline = "Marks points"\nmaintainer = "Studio"\ntype = "add-on"\nblender_version_min = "5.0.0"\nlicense = ["SPDX:GPL-3.0-or-later"]\n${extra}`;

// --- [TESTS] ---------------------------------------------------------------------------

it('check accepts a manifest the Blender extension builder takes and fails on one it refuses', async ({ expect, workspace }) => {
    const graph = await workspace.write({ 'apps/marker/blender_manifest.toml': manifest('1.2.3'), 'apps/marker/__init__.py': '' }).graph(blender);
    const task = { graph, project: 'marker_tools', target: 'check' };

    await expect(workspace.execute(runCommands, task)).resolves.toMatchObject({ success: true });

    workspace.write({ 'apps/marker/blender_manifest.toml': manifest('one') });

    await expect(workspace.execute(runCommands, task)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
});

it.for([
    { pack: 'a host pack', configuration: undefined, attached: ['marker_tools-1.2.3-linux_x64.zip'] },
    { pack: 'a release pack', configuration: 'release', attached: ['marker_tools-1.2.3-linux_x64.zip', 'marker_tools-1.2.3-macos_arm64.zip'] },
])('attach sends $attached of $pack beside archives left by an earlier version and another configuration', async ({ configuration, attached }, { expect, log, workspace }) => {
    const held = ['marker_tools-1.2.2-linux_x64.zip', 'marker_tools-1.2.3-linux_x64.zip', 'marker_tools-1.2.3-macos_arm64.zip'];
    onTestFinished(() => {
        Object.assign(machine, { platform: undefined, arch: undefined });
    });
    Object.assign(machine, { platform: 'linux', arch: 'x64' });
    workspace
        .write({ '.gitignore': '*.zip\n', 'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }', 'apps/marker/blender_manifest.toml': manifest('1.2.3', 'platforms = ["linux-x64", "macos-arm64"]\n'), ...Object.fromEntries(held.map((name) => [`apps/marker/${name}`, name])) })
        .committed();
    const graph = await workspace.graph(blender);

    await attach({ dryRun: true }, workspace.context({ graph, project: 'marker_tools', target: 'attach', configuration }));

    const [upload = ''] = String(log.mock.lastCall?.[0]).split('\n');

    expect(upload.split(' ').flatMap((word) => (word.endsWith('.zip') ? [basename(word)] : []))).toStrictEqual(attached);
});

it.live('nx-release-publish uploads the archives whose platform the configured store lacks, signed with the configured credential', ({ workspace }) =>
    Effect.gen(function* () {
        const uploads = yield* Queue.unbounded<{ readonly authorization: string | undefined; readonly files: readonly string[] }>();
        const listed = [
            { id: 'marker_tools', version: '1.2.3', platforms: ['linux-x64'] },
            { id: 'marker_tools', version: '1.2.2', platforms: ['macos-arm64'] },
        ];
        const store = Layer.mergeAll(
            HttpRouter.add('GET', '/api/v1/extensions/', HttpServerResponse.jsonUnsafe({ data: listed })),
            HttpRouter.add('POST', '/api/v1/extensions/marker_tools/versions/upload/', (request) =>
                HttpServerRequest.schemaBodyMultipart(Schema.Struct({ version_file: Multipart.FilesSchema })).pipe(
                    Effect.andThen(({ version_file: files }) => Queue.offer(uploads, { authorization: request.headers['authorization'], files: files.map(({ name }) => name) })),
                    Effect.as(HttpServerResponse.empty({ status: 201 })),
                    Effect.orDie,
                ),
            ),
        );
        const services = yield* Layer.build(HttpRouter.serve(store, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest)));
        const storeUrl = HttpServer.formatAddress(Context.get(services, HttpServer.HttpServer).address);
        vi.stubEnv('ADDON_STORE_TOKEN', 'secret-7');
        workspace
            .install(import.meta.resolve('@rasm/nx-blender/package.json'), import.meta.resolve('@rasm/nx/package.json'))
            .write({ '.gitignore': 'node_modules\n*.zip\n', 'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }', 'apps/marker/blender_manifest.toml': manifest('1.2.3', 'platforms = ["linux-x64", "macos-arm64"]\n') });
        const archives = { 'linux-x64': 'apps/marker/marker_tools-1.2.3-linux_x64.zip', 'macos-arm64': 'apps/marker/marker_tools-1.2.3-macos_arm64.zip' };
        yield* Effect.forEach(['linux-x64', 'macos-arm64'] as const, (platform) => Effect.promise(() => workspace.zip(archives[platform], { 'blender_manifest.toml': manifest('1.2.3', `platforms = ["${platform}"]\n`) })));
        workspace.committed('marker_tools@1.2.3');
        const graph = yield* Effect.promise(() => workspace.graph(blender, { credential: 'ADDON_STORE_TOKEN', storeUrl }));

        yield* Effect.promise(() => workspace.execute(releasePublish, { graph, project: 'marker_tools', target: 'nx-release-publish', configuration: 'release' }));

        assert.deepStrictEqual(yield* Queue.clear(uploads), [{ authorization: 'bearer secret-7', files: [basename(archives['macos-arm64'])] }]);
    }),
);
