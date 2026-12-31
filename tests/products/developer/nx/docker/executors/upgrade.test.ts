import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, makeMethods, vi } from '@effect/vitest';
import docker from '@rasm/nx-docker';
import { upgradeExecutor } from '@rasm/nx-docker/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Context, Effect, Formatter, Layer, Number, Option, Record, Schema } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const DIGESTS: Record.ReadonlyRecord<string, string> = { 'alpine:3.25': `sha256:${'4'.repeat(64)}`, 'database:19.1-alpine3.25': `sha256:${'2'.repeat(64)}`, 'debian:13.8-slim': `sha256:${'3'.repeat(64)}` };
const PINNED = `sha256:${'1'.repeat(64)}`;

const TAGS: Record.ReadonlyRecord<string, readonly string[]> = {
    alpine: ['3.24', '3.25', '3.25.1', 'edge'],
    database: ['19.0-alpine3.24', '19.0-alpine3.25', '19.1-alpine3.24', '19.1-alpine3.25', '19.2-bookworm'],
    debian: ['13.8-slim', '13.9'],
    gateway: ['2.9.0', 'v2.3.1', 'v2.4.0', 'v3'],
    postgres: ['17.2', '17.9', '17.10', '18', '18.1-alpine3.25', 'latest'],
};

const manifest = (images: Record.ReadonlyRecord<string, string>, version = '1.0.0') => `{\n\t"name": "stack",\n\t"version": "${version}",\n\t"nx": {"metadata": {"docker": {"images": ${Formatter.formatJson(images)}}}}\n}\n`;

const it = makeMethods(
    Workspace.it
        .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
        .extend('registry', ({ workspace }) =>
            Effect.fnUntraced(function* (onList: () => void = () => undefined) {
                const routes = Layer.mergeAll(
                    HttpRouter.add(
                        'GET',
                        '/v2/:name/tags/list',
                        HttpRouter.params.pipe(
                            Effect.tap(() => Effect.sync(onList)),
                            Effect.map(({ name = '' }) => Option.match(Record.get(TAGS, name), { onNone: () => HttpServerResponse.empty({ status: 404 }), onSome: (tags) => HttpServerResponse.jsonUnsafe({ name, tags }) })),
                        ),
                    ),
                    HttpRouter.add(
                        '*',
                        '/v2/:name/manifests/:tag',
                        HttpRouter.params.pipe(
                            Effect.map(({ name, tag }) =>
                                Option.match(Record.get(DIGESTS, `${name}:${tag}`), { onNone: () => HttpServerResponse.empty({ status: 404 }), onSome: (digest) => HttpServerResponse.empty({ status: 200, headers: { 'content-type': 'application/vnd.oci.image.index.v1+json', 'docker-content-digest': digest } }) }),
                            ),
                        ),
                    ),
                );
                const services = yield* Layer.build(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest)));
                const { host } = new URL(HttpServer.formatAddress(Context.get(services, HttpServer.HttpServer).address));
                workspace.write({ 'registries.json': Formatter.formatJson({ hosts: { [host]: { tls: 'disabled' } } }) });
                vi.stubEnv('REGCTL_CONFIG', join(workspace.root, 'registries.json'));
                return host;
            }),
        )
        .extend('upgraded', ({ workspace }) => async (files: Record.ReadonlyRecord<string, string>, options: { readonly dryRun?: boolean } = {}) => {
            const graph = await workspace.write({ 'nx.json': '{}', 'stack/project.json': '{ "name": "stack" }', ...files }).graph(docker);
            const task = { graph, project: 'stack', target: 'upgrade' };
            const {
                commands: [step],
            } = await workspace.targetOptions(Schema.Struct({ commands: Schema.Tuple([Schema.Struct({ options: Schema.Record(Schema.String, Schema.Unknown) })]) }), task);
            const [{ status, ...ended }] = await Promise.allSettled([upgradeExecutor({ ...step.options, ...options }, workspace.context(task))]);
            return { status, reason: 'reason' in ended ? globalThis.String(ended.reason) : '', contents: Record.map(files, (_, file) => readFileSync(join(workspace.root, file), 'utf-8')) };
        }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.live('moves each image pin to the newest tag its registry lists in the form of the pin, keeping every other byte', ({ registry, upgraded }) =>
    Effect.gen(function* () {
        const host = yield* registry();
        const images = { numbered: `${host}/postgres:17.2`, suffixed: `${host}/database:19.0-alpine3.24@${PINNED}`, prefixed: `${host}/gateway:v2.3.1`, newest: `${host}/debian:13.8-slim@${PINNED}`, untagged: `${host}/alpine` };
        const expectedImages = { numbered: `${host}/postgres:17.10`, suffixed: `${host}/database:19.1-alpine3.25@sha256:${'2'.repeat(64)}`, prefixed: `${host}/gateway:v2.4.0`, newest: `${host}/debian:13.8-slim@sha256:${'3'.repeat(64)}`, untagged: `${host}/alpine` };

        const { contents } = yield* Effect.promise(() => upgraded({ 'stack/package.json': manifest(images) }));

        assert.deepStrictEqual(contents, { 'stack/package.json': manifest(expectedImages) });
    }),
);

it.live('moves the images of FROM instructions, leaving build stages, scratch, and interpolated tags', ({ registry, upgraded }) =>
    Effect.gen(function* () {
        const host = yield* registry();
        const dockerfile = (tag: string, digest: string) =>
            `# syntax=docker/dockerfile:1\nARG VERSION=3.24\nFROM --platform=linux/amd64 ${host}/alpine:${tag} AS builder\nENV ESCAPED=foo\\\\\nFROM ${host}/alpine:${tag}@${digest} AS tools\nRUN echo ${host}/alpine:3.24\nFROM builder AS runner\nFROM scratch\nFROM ${host}/alpine:\${VERSION}\n`;

        const { contents } = yield* Effect.promise(() => upgraded({ 'stack/Dockerfile': dockerfile('3.24', PINNED) }));

        assert.deepStrictEqual(contents, { 'stack/Dockerfile': dockerfile('3.25', `sha256:${'4'.repeat(64)}`) });
    }),
);

it.live('prints each move under a dry run and writes nothing', ({ log, registry, upgraded }) =>
    Effect.gen(function* () {
        const host = yield* registry();
        const files = { 'stack/package.json': manifest({ service: `${host}/postgres:17.2` }), 'stack/Dockerfile': `FROM ${host}/alpine:3.24\n` };

        const { contents } = yield* Effect.promise(() => upgraded(files, { dryRun: true }));

        assert.deepStrictEqual(contents, files);
        assert.deepStrictEqual(log.mock.calls, [[`stack/package.json:service ${host}/postgres:17.2 -> ${host}/postgres:17.10`], [`stack/Dockerfile:1 ${host}/alpine:3.24 -> ${host}/alpine:3.25`]]);
    }),
);

it.live('keeps what another upgrade writes to the package.json while the registry lists tags', ({ registry, upgraded, workspace }) =>
    Effect.gen(function* () {
        const host = yield* registry(() => {
            workspace.write({ 'stack/package.json': readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8').replace('1.0.0', '1.1.0') });
        });

        const { contents } = yield* Effect.promise(() => upgraded({ 'stack/package.json': manifest({ service: `${host}/postgres:17.2` }) }));

        assert.deepStrictEqual(contents, { 'stack/package.json': manifest({ service: `${host}/postgres:17.10` }, '1.1.0') });
    }),
);

it.live('fails naming the repository the registry lacks, after moving every other image', ({ registry, upgraded }) =>
    Effect.gen(function* () {
        const host = yield* registry();

        const { status, reason, contents } = yield* Effect.promise(() => upgraded({ 'stack/package.json': manifest({ service: `${host}/postgres:17.2`, removed: `${host}/removed:1.0` }) }));

        assert.strictEqual(status, 'rejected');
        assert.include(reason, `${host}/removed`);
        assert.deepStrictEqual(contents, { 'stack/package.json': manifest({ service: `${host}/postgres:17.10`, removed: `${host}/removed:1.0` }) });
    }),
);

it.live('starts no more registry lookups at once than the run has slots', ({ upgraded, workspace }) =>
    Effect.gen(function* () {
        const pinned = (tag: string) => manifest(Record.fromEntries(Array.makeBy(12, (index) => [`image-${index}`, `registry.example/image-${index}:${tag}`] as const)));
        vi.stubEnv('NX_PARALLEL', '2');
        workspace.commands({ regctl: 'echo + >> lookups.txt\nsleep 0.1\necho 1.1\necho - >> lookups.txt' });

        const { contents } = yield* Effect.promise(() => upgraded({ 'stack/package.json': pinned('1.0') }));
        const running = Array.scan(readFileSync(join(workspace.root, 'lookups.txt'), 'utf-8').trim().split('\n'), 0, (count, mark) => count + (mark === '+' ? 1 : -1));

        assert.deepStrictEqual(contents, { 'stack/package.json': pinned('1.1') });
        assert.isAtMost(Array.max(running, Number.Order), 2);
    }),
);

it.live('refuses images a package.json states in another form in its upgrade, naming the file', ({ upgraded }) =>
    Effect.gen(function* () {
        const files = { 'stack/package.json': '{ "name": "stack", "nx": { "metadata": { "docker": { "images": { "service": 17 } } } } }' };

        const { status, reason, contents } = yield* Effect.promise(() => upgraded(files));

        assert.strictEqual(status, 'rejected');
        assert.include(reason, 'stack/package.json: undecodable');
        assert.deepStrictEqual(contents, files);
    }),
);
