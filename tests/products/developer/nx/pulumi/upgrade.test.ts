import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { execute as dockerUpgrade } from '@rasm/nx-docker/executors/upgrade';
import pulumi from '@rasm/nx-pulumi';
import { execute as pulumiUpgrade } from '@rasm/nx-pulumi/executors/upgrade';
import { prependPath, taskGraph, it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const serializeServed = (served: Readonly<Record<string, readonly object[]>>): Readonly<Record<string, string>> => Object.fromEntries(Object.entries(served).map(([path, listed]) => [path, listed.map((document) => JSON.stringify(document)).join('\n')] as const));

const program = (metadata: string) => `{\n  "name": "infra", "bin": "./stacks.mjs",\n  "dependencies": { "@pulumi/pulumi": "*" },\n  "nx": { "metadata": { "pulumi": ${metadata} } }\n}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('upgraded', ({ workspace }, { onCleanup }) => {
        onCleanup(() => {
            vi.unstubAllGlobals();
        });
        return async (metadata: string, served: Readonly<Record<string, readonly object[]>>, options: { readonly dryRun?: boolean } = {}, meanwhile = '') => {
            const documents = serializeServed(served);
            const graph = await workspace.write({ ...documents, 'package.json': '{"name":"root","workspaces":["packages/*"]}', 'packages/infra/package.json': program(metadata), 'packages/infra/stacks.mjs': 'export {};\n' }).graph(pulumi);
            prependPath(join(workspace.root, '.bin'), { gh: `${meanwhile}\nexec jq --compact-output "$4" '${workspace.root}'/"\${5%\\?per_page=100}"` });
            vi.stubGlobal('fetch', ({ host, pathname }: URL) => Promise.resolve(new Response(documents[`${host}${pathname}`], { status: `${host}${pathname}` in documents ? 200 : 404 })));
            const [ended] = await Promise.allSettled([workspace.execute(pulumiUpgrade, graph, 'infra', 'upgrade--pulumi', undefined, options)]);
            return { ...ended, written: readFileSync(join(workspace.root, 'packages/infra/package.json'), 'utf-8') };
        };
    });

describe('pulumi upgrade', () => {
    it.for([
        {
            case: 'a Pulumi plugin past a draft and a prerelease published before the pinned release, to a release of a later page',
            pinned: '{ "packages": { "random": { "source": "random", "version": "4.16.0" } } }',
            served: RANDOM,
            moved: '{ "packages": { "random": { "source": "random", "version": "4.18.0" } } }',
        },
        {
            case: 'a Terraform provider whose address names no host, from registry.opentofu.org',
            pinned: '{ "packages": { "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } } }',
            served: HOSTINGER,
            moved: '{ "packages": { "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } } }',
        },
        {
            case: 'a Terraform provider from the registry host its address names, whose versions carry no date',
            pinned: '{ "packages": { "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.48.0"] } } }',
            served: {
                'repos/pulumi/pulumi-terraform-provider/releases': HOSTINGER['repos/pulumi/pulumi-terraform-provider/releases'],
                'registry.terraform.io/.well-known/terraform.json': [{ 'modules.v1': '/v1/modules/', 'providers.v1': '/v1/providers' }],
                'registry.terraform.io/v1/providers/aminueza/minio/versions': [{ id: 'aminueza/minio', versions: [{ version: '3.47.0' }, { version: '3.49.1' }, { version: '3.48.0' }], warnings: null }],
            },
            moved: '{ "packages": { "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.49.1"] } } }',
        },
        {
            case: 'a release asset past newer releases lacking the renamed asset or its digest',
            pinned: '{ "assets": { "nx-cache-aws-arm64": { "url": "https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0-rc.1/nx-cache-aws-v1.5.0-rc.1-linux-arm64", "digest": "sha256:cdd6d6b152b35df607d0fd5d01968311be700286f9808b7093f90258164aed97" } } }',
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
            moved: '{ "assets": { "nx-cache-aws-arm64": { "url": "https://github.com/nxcite/nx-cache-server/releases/download/v1.5.0/nx-cache-aws-v1.5.0-linux-arm64", "digest": "sha256:9f2c4e1a7b3d5f8e0c6a2b4d1e3f5a7c9b0d2e4f6a8c1b3d5e7f9a0c2e4b6d8f" } } }',
        },
    ])('moves $case, keeping every other byte of package.json', async ({ pinned, served, moved }, { upgraded }) => {
        const result = await upgraded(pinned, served);

        expect(result).toMatchObject({ status: 'fulfilled', written: program(moved) });
    });

    it('prints each move and writes nothing under a dry run', async ({ upgraded, log }) => {
        const pinned = '{ "packages": { "random": { "source": "random", "version": "4.16.0" } } }';

        const result = await upgraded(pinned, RANDOM, { dryRun: true });

        expect(result).toMatchObject({ status: 'fulfilled', written: program(pinned) });
        expect(log).toHaveBeenCalledWith(expect.stringContaining('random pulumi/pulumi-random 4.16.0 -> 4.18.0'));
    });

    it('fails the run where a source refuses its listing, still moving the pins every other source lists', async ({ upgraded }) => {
        const result = await upgraded('{ "packages": { "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } } }', HOSTINGER);

        expect(result).toMatchObject({
            status: 'rejected',
            reason: { message: expect.stringContaining('pulumi/pulumi-random/releases') as unknown },
            written: program('{ "packages": { "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } } }'),
        });
    });

    it('keeps what another upgrade writes to the package.json while gh lists releases', async ({ upgraded, workspace }) => {
        const file = join(workspace.root, 'packages/infra/package.json');

        const { written } = await upgraded('{ "packages": { "random": { "source": "random", "version": "4.16.0" } } }', RANDOM, {}, `printf '\\n' >> '${file}'`);

        expect(written).toBe(`${program('{ "packages": { "random": { "source": "random", "version": "4.18.0" } } }')}\n`);
    });

    it('aggregates upgrade--pulumi and upgrade--docker under one upgrade target on infra and runs both executors cleanly', async ({ workspace }) => {
        const documents = serializeServed(RANDOM);
        const combinedManifest = JSON.stringify(
            {
                name: 'infra',
                bin: './stacks.mjs',
                dependencies: { '@pulumi/pulumi': '*' },
                nx: {
                    metadata: {
                        pulumi: { packages: { random: { source: 'random', version: '4.16.0' } } },
                        docker: { images: { traefik: 'traefik:v3.8.0' } },
                    },
                },
            },
            null,
            4,
        );
        const merged = {
            createNodes: [
                '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
                async (files: readonly string[], options: Record<string, unknown> | undefined, context: Parameters<NonNullable<typeof pulumi.createNodes>[1]>[2]) => [
                    ...(await (pulumi.createNodes?.[1](
                        files.filter((file) => file.endsWith('package.json')),
                        options,
                        context,
                    ) ?? [])),
                    ...(await (docker.createNodes?.[1](files, options, context) ?? [])),
                ],
            ] as const,
        };
        const graph = await workspace
            .write({
                ...documents,
                'package.json': '{"name":"root","workspaces":["packages/*"]}',
                'packages/infra/package.json': `${combinedManifest}\n`,
                'packages/infra/stacks.mjs': 'export {};\n',
            })
            .graph(merged);
        prependPath(join(workspace.root, '.bin'), {
            gh: `exec jq --compact-output "$4" '${workspace.root}'/"\${5%\\?per_page=100}"`,
            regctl: String.raw`printf '%s\n' v3.8.0 v3.9.0`,
        });

        const { dependencies } = taskGraph(graph, ['infra'], ['upgrade']);
        const first = await workspace.execute(pulumiUpgrade, graph, 'infra', 'upgrade--pulumi');
        const second = await workspace.execute(dockerUpgrade, graph, 'infra', 'upgrade--docker');
        const updated = readFileSync(join(workspace.root, 'packages/infra/package.json'), 'utf-8');

        expect({
            succeeded: [first.success, second.success],
            executors: {
                upgrade: graph.nodes['infra']?.data.targets?.['upgrade']?.executor,
                pulumi: graph.nodes['infra']?.data.targets?.['upgrade--pulumi']?.executor,
                docker: graph.nodes['infra']?.data.targets?.['upgrade--docker']?.executor,
            },
            dependencies: dependencies['infra:upgrade']?.map(({ id }) => id).toSorted(),
        }).toStrictEqual({
            succeeded: [true, true],
            executors: {
                upgrade: 'nx:noop',
                pulumi: '@rasm/nx-pulumi:upgrade',
                docker: '@rasm/nx-docker:upgrade',
            },
            dependencies: ['infra:upgrade--docker', 'infra:upgrade--pulumi'],
        });
        expect(updated).toContain('"version": "4.18.0"');
        expect(updated).toContain('"traefik": "traefik:v3.9.0"');
    });
});
