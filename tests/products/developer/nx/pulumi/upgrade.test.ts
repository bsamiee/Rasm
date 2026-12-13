import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { upgrade as upgradeImages } from '@rasm/nx-docker/executors/upgrade/executor';
import pulumi from '@rasm/nx-pulumi';
import { upgrade } from '@rasm/nx-pulumi/executors/upgrade/executor';
import type { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record, Schema } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { describe, expect, onTestFinished, vi } from 'vitest';

const { it } = Workspace;
const transport = vi.hoisted((): { client?: HttpClient.HttpClient | undefined } => ({}));

vi.mock(import('@rasm/nx/runtime'), async (actual) => {
    const { Runtime: actualRuntime } = await actual();
    const provide = <A, E>(run: Effect.Effect<A, E, Runtime['Services']>) => actualRuntime.provide(transport.client === undefined ? run : Effect.provideService(run, HttpClient.HttpClient, transport.client));
    return {
        Runtime: Object.assign(<A, E>(run: Effect.Effect<A, E, Runtime['Services']>) => provide(run).pipe(Effect.runPromise), {
            layer: actualRuntime.layer,
            provide,
            normalizeError: actualRuntime.normalizeError,
        }),
    };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANDOM = {
    'repos/pulumi/pulumi-random/releases': [
        [
            { tag_name: 'v5.0.0', draft: true, published_at: null, assets: [] },
            { tag_name: 'v5.0.0-alpha.1', draft: false, published_at: '2025-12-01T10:00:00Z', assets: [] },
            { tag_name: 'v4.17.0', draft: false, published_at: '2026-03-01T10:00:00Z', assets: [] },
            { tag_name: 'v4.16.0', draft: false, published_at: '2026-01-10T10:00:00Z', assets: [] },
        ],
        [{ tag_name: 'v4.18.0', draft: false, published_at: '2026-04-02T10:00:00Z', assets: [] }],
    ],
};
const HOSTINGER = {
    'repos/pulumi/pulumi-terraform-provider/releases': [[{ tag_name: 'v1.5.1', draft: false, published_at: '2026-02-03T18:20:00Z', assets: [] }]],
    'registry.opentofu.org/.well-known/terraform.json': [{ 'modules.v1': '/v1/modules/', 'providers.v1': '/v1/providers/' }],
    'registry.opentofu.org/v1/providers/hostinger/hostinger/versions': [
        {
            versions: [
                { version: '0.1.23', discovered: '2026-01-05T09:00:00Z' },
                { version: '0.1.25', discovered: '2026-04-11T09:00:00Z' },
                { version: '0.1.24', discovered: '2026-02-20T09:00:00Z' },
            ],
        },
    ],
};

const Upgrade = Schema.Struct({ commands: Schema.Tuple([Schema.Struct({ executor: Schema.Literal('@rasm/nx-pulumi:upgrade'), options: Schema.Record(Schema.String, Schema.Unknown) })]) });
const Merged = Schema.Struct({ commands: Schema.Array(Schema.Struct({ executor: Schema.String, options: Schema.Record(Schema.String, Schema.Unknown) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const serializeServed = Record.map((listed: readonly object[]) => listed.map((document) => Formatter.formatJson(document)).join('\n'));

const manifest = (metadata: string) => `{\n  "name": "infra", "bin": "./stacks.mjs",\n  "nx": { "metadata": { "pulumi": ${metadata} } }\n}\n`;
const project = (packages: string) => `{ "name": "infra", "runtime": "nodejs", "packages": ${packages} }\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend(
        'upgraded',
        ({ workspace }) =>
            async ({ pinned, served, options = {}, meanwhile = '' }: { readonly pinned: { readonly project?: string; readonly manifest?: string }; readonly served: Record.ReadonlyRecord<string, readonly object[]>; readonly options?: { readonly dryRun?: boolean }; readonly meanwhile?: string }) => {
                const documents = serializeServed(served);
                const graph = await workspace
                    .write({ ...documents, 'package.json': '{"name":"root","workspaces":["packages/*"]}', 'packages/infra/Pulumi.json': pinned.project ?? project('{}'), 'packages/infra/package.json': pinned.manifest ?? manifest('{}'), 'packages/infra/stacks.mjs': 'export {};\n' })
                    .graph(pulumi);
                Workspace.prependPath(join(workspace.root, '.bin'), { gh: `${meanwhile}\nexec jq --compact-output "$4" '${workspace.root}'/"\${5%\\?per_page=100}"` });
                transport.client = HttpClient.make((request) => {
                    const { host, pathname } = new URL(request.url);
                    return Effect.succeed(HttpClientResponse.fromWeb(request, new Response(documents[`${host}${pathname}`], { status: `${host}${pathname}` in documents ? 200 : 404 })));
                });
                onTestFinished(() => {
                    transport.client = undefined;
                });
                const {
                    commands: [step],
                } = Schema.decodeUnknownSync(Upgrade)(graph.nodes['infra']?.data.targets?.['upgrade']?.options);
                const [ended] = await Promise.allSettled([upgrade({ ...step.options, ...options }, workspace.context({ graph, project: 'infra', target: 'upgrade' }))]);
                return { ...ended, written: { project: readFileSync(join(workspace.root, 'packages/infra/Pulumi.json'), 'utf-8'), manifest: readFileSync(join(workspace.root, 'packages/infra/package.json'), 'utf-8') } };
            },
    );

describe('pulumi upgrade', () => {
    test.for([
        {
            case: 'Pulumi plugin past draft and prerelease published before pinned release, to release of later page',
            pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') },
            served: RANDOM,
            moved: { project: project('{ "random": { "source": "random", "version": "4.18.0" } }') },
        },
        {
            case: 'Terraform provider whose address names no host, from registry.opentofu.org',
            pinned: { project: project('{ "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } }') },
            served: HOSTINGER,
            moved: { project: project('{ "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } }') },
        },
        {
            case: 'Terraform provider from registry host its address names, whose versions carry no date',
            pinned: { project: project('{ "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.48.0"] } }') },
            served: {
                'repos/pulumi/pulumi-terraform-provider/releases': HOSTINGER['repos/pulumi/pulumi-terraform-provider/releases'],
                'registry.terraform.io/.well-known/terraform.json': [{ 'modules.v1': '/v1/modules/', 'providers.v1': '/v1/providers' }],
                'registry.terraform.io/v1/providers/aminueza/minio/versions': [{ id: 'aminueza/minio', versions: [{ version: '3.47.0' }, { version: '3.49.1' }, { version: '3.48.0' }], warnings: null }],
            },
            moved: { project: project('{ "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.49.1"] } }') },
        },
        {
            case: 'release asset past newer releases lacking renamed asset or its digest',
            pinned: { manifest: manifest('{ "assets": { "nx-cache-aws-arm64": { "url": "https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0-rc.1/nx-cache-aws-v1.5.0-rc.1-linux-arm64", "digest": "sha256:cdd6d6b152b35df607d0fd5d01968311be700286f9808b7093f90258164aed97" } } }') },
            served: {
                'repos/nxcite/nx-cache-server/releases': [
                    [
                        {
                            tag_name: 'v1.7.0',
                            draft: false,
                            published_at: '2026-09-01T10:00:00Z',
                            assets: [{ name: 'nx-cache-aws-v1.7.0-linux-arm64', browser_download_url: 'https://github.com/nxcite/nx-cache-server/releases/download/v1.7.0/nx-cache-aws-v1.7.0-linux-arm64', digest: null }],
                        },
                        {
                            tag_name: 'v1.6.0',
                            draft: false,
                            published_at: '2026-08-01T10:00:00Z',
                            assets: [{ name: 'nx-cache-aws-v1.6.0-linux-x86_64', browser_download_url: 'https://github.com/nxcite/nx-cache-server/releases/download/v1.6.0/nx-cache-aws-v1.6.0-linux-x86_64', digest: 'sha256:0cb2f024ddfea4e1e409525051f9cc26d1d15ced66e834298dd3623753370564' }],
                        },
                        {
                            tag_name: 'v1.5.0',
                            draft: false,
                            published_at: '2026-07-01T10:00:00Z',
                            assets: [{ name: 'nx-cache-aws-v1.5.0-linux-arm64', browser_download_url: 'https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0/nx-cache-aws-v1.5.0-linux-arm64', digest: 'sha256:9f2c4e1a7b3d5f8e0c6a2b4d1e3f5a7c9b0d2e4f6a8c1b3d5e7f9a0c2e4b6d8f' }],
                        },
                        {
                            tag_name: 'v1.5.0-rc.1',
                            draft: false,
                            published_at: '2026-06-01T10:00:00Z',
                            assets: [{ name: 'nx-cache-aws-v1.5.0-rc.1-linux-arm64', browser_download_url: 'https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0-rc.1/nx-cache-aws-v1.5.0-rc.1-linux-arm64', digest: 'sha256:cdd6d6b152b35df607d0fd5d01968311be700286f9808b7093f90258164aed97' }],
                        },
                    ],
                ],
            },
            moved: { manifest: manifest('{ "assets": { "nx-cache-aws-arm64": { "url": "https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0/nx-cache-aws-v1.5.0-linux-arm64", "digest": "sha256:9f2c4e1a7b3d5f8e0c6a2b4d1e3f5a7c9b0d2e4f6a8c1b3d5e7f9a0c2e4b6d8f" } } }') },
        },
    ])('moves $case, keeping every other byte of its file', async ({ pinned, served, moved }, { upgraded }) => {
        const result = await upgraded({ pinned, served });

        expect(result).toMatchObject({ status: 'fulfilled', written: moved });
    });

    test('prints each move and writes nothing under a dry run', async ({ upgraded, log }) => {
        const pinned = { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') };

        const result = await upgraded({ pinned, served: RANDOM, options: { dryRun: true } });

        expect(result).toMatchObject({ status: 'fulfilled', written: pinned });
        expect(log).toHaveBeenCalledWith(expect.stringContaining('random pulumi/pulumi-random 4.16.0 -> 4.18.0'));
    });

    test('fails the run where a source refuses its listing, still moving the pins every other source lists', async ({ upgraded }) => {
        const result = await upgraded({ pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } }') }, served: HOSTINGER });

        const message: unknown = expect.stringContaining('pulumi/pulumi-random/releases');

        expect(result).toMatchObject({
            status: 'rejected',
            reason: { message },
            written: { project: project('{ "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } }') },
        });
    });

    test('keeps what another upgrade writes to Pulumi.json while gh lists releases', async ({ upgraded, workspace }) => {
        const file = join(workspace.root, 'packages/infra/Pulumi.json');

        const { written } = await upgraded({ pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') }, served: RANDOM, meanwhile: `printf '\\n' >> '${file}'` });

        expect(written.project).toBe(`${project('{ "random": { "source": "random", "version": "4.18.0" } }')}\n`);
    });

    test('merges the Pulumi and Docker upgrades into one upgrade target on infra whose steps both run cleanly', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...serializeServed(RANDOM),
                'package.json': '{"name":"root","workspaces":["packages/*"]}',
                'packages/infra/Pulumi.json': project('{ "random": { "source": "random", "version": "4.16.0" } }'),
                'packages/infra/package.json': `${Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', nx: { metadata: { docker: { images: { traefik: 'traefik:v3.8.0' } } } } }, { space: 4 })}\n`,
                'packages/infra/stacks.mjs': 'export {};\n',
            })
            .graph({
                createNodes: [
                    '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
                    async (files, options: undefined, context) => [
                        ...(await (pulumi.createNodes?.[1](
                            files.filter((file) => file.endsWith('package.json')),
                            options,
                            context,
                        ) ?? [])),
                        ...(await (docker.createNodes?.[1](files, options, context) ?? [])),
                    ],
                ],
            });
        Workspace.prependPath(join(workspace.root, '.bin'), {
            gh: `exec jq --compact-output "$4" '${workspace.root}'/"\${5%\\?per_page=100}"`,
            regctl: String.raw`printf '%s\n' v3.8.0 v3.9.0`,
        });

        const merged = graph.nodes['infra']?.data.targets?.['upgrade'];
        const { commands } = Schema.decodeUnknownSync(Merged)(merged?.options);
        const context = workspace.context({ graph, project: 'infra', target: 'upgrade' });
        const executors = new Map([
            ['@rasm/nx-pulumi:upgrade', upgrade],
            ['@rasm/nx-docker:upgrade', upgradeImages],
        ]);
        const succeeded = await Effect.runPromise(Effect.forEach(commands, ({ executor, options }) => Effect.promise(() => Promise.resolve(executors.get(executor)?.(options, context))).pipe(Effect.map((ran) => ran?.success))));
        const [updatedProject, updated] = ['Pulumi.json', 'package.json'].map((file) => readFileSync(join(workspace.root, 'packages/infra', file), 'utf-8'));

        expect({
            succeeded,
            executor: merged?.executor,
            parallelism: merged?.parallelism,
            commands,
            dependencies: Workspace.taskGraph({ graph, projects: ['infra'], targets: ['upgrade'] }).dependencies['infra:upgrade'],
        }).toStrictEqual({
            succeeded: [true, true],
            executor: '@rasm/nx:upgrade',
            parallelism: false,
            commands: [
                { executor: '@rasm/nx-pulumi:upgrade', options: {} },
                { executor: '@rasm/nx-docker:upgrade', options: { manifest: 'packages/infra/package.json', dockerfiles: [] } },
            ],
            dependencies: [],
        });
        expect(updatedProject).toContain('"version": "4.18.0"');
        expect(updated).toContain('"traefik": "traefik:v3.9.0"');
    });
});
