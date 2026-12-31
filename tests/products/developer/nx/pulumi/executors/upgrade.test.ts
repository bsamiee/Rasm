import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import pulumi from '@rasm/nx-pulumi';
import { upgradeExecutor } from '@rasm/nx-pulumi/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Number, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Upgrade = Schema.Struct({ commands: Schema.Tuple([Schema.Struct({ executor: Schema.Literal('@rasm/nx-pulumi:upgrade'), options: Schema.Record(Schema.String, Schema.Unknown) })]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const serializeServed = Record.map((listed: readonly object[]) => listed.map((document) => Formatter.formatJson(document)).join('\n'));

// --- [FIXTURES] ------------------------------------------------------------------------

const MOVED = `sha256:${'9'.repeat(64)}`;
const PINNED = `sha256:${'c'.repeat(64)}`;

const manifest = (metadata: string) => `{\n  "name": "infra", "main": "./stacks.mjs",\n  "nx": { "metadata": { "pulumi": ${metadata} } }\n}\n`;
const project = (packages: string) => `{ "name": "infra", "runtime": "nodejs", "packages": ${packages} }\n`;
const release = (tag: string, published: string | null, assets: readonly object[] = []) => ({ tag_name: tag, draft: published === null, published_at: published, assets });

const cacheServer = (version: string, architecture: string) => {
    const name = `nx-cache-aws-${version}-linux-${architecture}`;
    return { name, url: `https://github.com/nxcite/nx-cache-server/releases/download/${version}/${name}` };
};

const cachePin = (version: string, digest: string) => manifest(`{ "assets": { "nx-cache-aws-arm64": { "url": "${cacheServer(version, 'arm64').url}", "digest": "${digest}" } } }`);

const cacheRelease = (version: string, published: string, architecture: string, digest: string | null) => {
    const { name, url } = cacheServer(version, architecture);
    return release(version, published, [{ name, browser_download_url: url, digest }]);
};

const HOSTINGER = {
    'repos/pulumi/pulumi-terraform-provider/releases': [[release('v1.5.1', '2026-02-03T18:20:00Z')]],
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

const RANDOM = { 'repos/pulumi/pulumi-random/releases': [[release('v5.0.0', null), release('v5.0.0-alpha.1', '2025-12-01T10:00:00Z'), release('v4.17.0', '2026-03-01T10:00:00Z'), release('v4.16.0', '2026-01-10T10:00:00Z')], [release('v4.18.0', '2026-04-02T10:00:00Z')]] };

const { it } = Workspace;

const test = it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend(
        'upgraded',
        ({ workspace }) =>
            async ({ pinned, responses, options = {}, meanwhile = '' }: { readonly pinned: { readonly project?: string; readonly manifest?: string }; readonly responses: Record.ReadonlyRecord<string, readonly object[]>; readonly options?: { readonly dryRun?: boolean }; readonly meanwhile?: string }) => {
                const documents = serializeServed(responses);
                const graph = await workspace
                    .write({ ...documents, 'package.json': '{"name":"root","workspaces":["packages/*"]}', 'packages/infra/Pulumi.json': pinned.project ?? project('{}'), 'packages/infra/package.json': pinned.manifest ?? manifest('{}'), 'packages/infra/stacks.mjs': 'export {};\n' })
                    .install(import.meta.resolve('@rasm/nx-pulumi/package.json'))
                    .graph(pulumi);
                workspace.commands({ gh: `${meanwhile}\nexec jq --compact-output "$4" '${workspace.root}'/"\${5%\\?per_page=100}"` });
                vi.spyOn(globalThis, 'fetch').mockImplementation((input, init) => {
                    const { host, pathname } = new URL(new Request(input, init).url);
                    const body = documents[`${host}${pathname}`];
                    return Promise.resolve(body === undefined ? new Response(null, { status: 404 }) : new Response(body));
                });
                const {
                    commands: [step],
                } = Schema.decodeUnknownSync(Upgrade)(graph.nodes['infra']?.data.targets?.['upgrade']?.options);
                const [ended] = await Promise.allSettled([upgradeExecutor({ ...step.options, ...options }, workspace.context({ graph, project: 'infra', target: 'upgrade' }))]);
                return { ...ended, files: { project: readFileSync(join(workspace.root, 'packages/infra/Pulumi.json'), 'utf-8'), manifest: readFileSync(join(workspace.root, 'packages/infra/package.json'), 'utf-8') } };
            },
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('pulumi upgrade', () => {
    test.for([
        {
            case: 'Pulumi plugin past draft and prerelease published before pinned release, to release of later page',
            pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') },
            responses: RANDOM,
            expected: { project: project('{ "random": { "source": "random", "version": "4.18.0" } }') },
        },
        {
            case: 'Terraform provider whose address names no host, from registry.opentofu.org',
            pinned: { project: project('{ "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } }') },
            responses: HOSTINGER,
            expected: { project: project('{ "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } }') },
        },
        {
            case: 'Terraform provider from registry host its address names, whose versions carry no date',
            pinned: { project: project('{ "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.48.0"] } }') },
            responses: {
                'repos/pulumi/pulumi-terraform-provider/releases': HOSTINGER['repos/pulumi/pulumi-terraform-provider/releases'],
                'registry.terraform.io/.well-known/terraform.json': [{ 'modules.v1': '/v1/modules/', 'providers.v1': '/v1/providers' }],
                'registry.terraform.io/v1/providers/aminueza/minio/versions': [{ id: 'aminueza/minio', versions: [{ version: '3.47.0' }, { version: '3.49.1' }, { version: '3.48.0' }], warnings: null }],
            },
            expected: { project: project('{ "minio": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["registry.terraform.io/aminueza/minio", "3.49.1"] } }') },
        },
        {
            case: 'release asset past newer releases lacking renamed asset or its digest',
            pinned: { manifest: cachePin('v1.5.0-rc.1', PINNED) },
            responses: {
                'repos/nxcite/nx-cache-server/releases': [
                    [cacheRelease('v1.7.0', '2026-09-01T10:00:00Z', 'arm64', null), cacheRelease('v1.6.0', '2026-08-01T10:00:00Z', 'x86_64', PINNED), cacheRelease('v1.5.0', '2026-07-01T10:00:00Z', 'arm64', MOVED), cacheRelease('v1.5.0-rc.1', '2026-06-01T10:00:00Z', 'arm64', PINNED)],
                ],
            },
            expected: { manifest: cachePin('v1.5.0', MOVED) },
        },
    ])('moves $case, keeping every other byte of its file', async ({ pinned, responses, expected }, { upgraded }) => {
        const result = await upgraded({ pinned, responses });

        expect(result).toMatchObject({ status: 'fulfilled', files: expected });
    });

    test('prints each move and writes nothing under a dry run', async ({ upgraded, log }) => {
        const pinned = { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') };

        const result = await upgraded({ pinned, responses: RANDOM, options: { dryRun: true } });

        expect(result).toMatchObject({ status: 'fulfilled', files: pinned });
        expect(log).toHaveBeenCalledWith(expect.stringContaining('random pulumi/pulumi-random 4.16.0 -> 4.18.0'));
    });

    test('fails the run where a source refuses its listing, still moving the pins every other source lists', async ({ upgraded }) => {
        const result = await upgraded({ pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.23"] } }') }, responses: HOSTINGER });

        const message: unknown = expect.stringContaining('pulumi/pulumi-random/releases');

        expect(result).toMatchObject({ status: 'rejected', reason: { message }, files: { project: project('{ "random": { "source": "random", "version": "4.16.0" }, "hostinger": { "source": "terraform-provider", "version": "1.5.1", "parameters": ["hostinger/hostinger", "0.1.25"] } }') } });
    });

    test('refuses an asset no GitHub release holds in its own run, with the graph of the project still read', async ({ upgraded }) => {
        const message: unknown = expect.stringMatching(/packages\/infra\/package\.json.*mirror/sv);

        await expect(upgraded({ pinned: { manifest: manifest('{ "assets": { "mirror": { "url": "https://example.com/releases/cache.tar.gz" } } }') }, responses: {} })).resolves.toMatchObject({ status: 'rejected', reason: { message } });
    });

    test('keeps what another upgrade writes to Pulumi.json while gh lists releases', async ({ upgraded, workspace }) => {
        const file = join(workspace.root, 'packages/infra/Pulumi.json');

        const { files } = await upgraded({ pinned: { project: project('{ "random": { "source": "random", "version": "4.16.0" } }') }, responses: RANDOM, meanwhile: `printf '\\n' >> '${file}'` });

        expect(files.project).toBe(`${project('{ "random": { "source": "random", "version": "4.18.0" } }')}\n`);
    });

    test('starts no more release listings at once than the run has slots', async ({ upgraded, workspace }) => {
        const sources = Array.makeBy(12, (index) => `source-${index}`);
        const pinned = (version: string) => project(Formatter.formatJson(Record.fromIterableWith(sources, (source) => [source, { source, version }])));
        const log = join(workspace.root, 'lookups.txt');
        vi.stubEnv('NX_PARALLEL', '2');

        const result = await upgraded({
            pinned: { project: pinned('1.0.0') },
            responses: Record.fromIterableWith(sources, (source) => [`repos/pulumi/pulumi-${source}/releases`, [[release('v1.0.0', '2026-01-01T10:00:00Z'), release('v1.1.0', '2026-02-01T10:00:00Z')]]]),
            meanwhile: `echo + >> '${log}'\nsleep 0.1\necho - >> '${log}'`,
        });
        const running = Array.scan(readFileSync(log, 'utf-8').trim().split('\n'), 0, (count, mark) => count + (mark === '+' ? 1 : -1));

        expect(result).toMatchObject({ status: 'fulfilled', files: { project: pinned('1.1.0') } });
        expect(Array.max(running, Number.Order)).toBeLessThanOrEqual(2);
    });
});
