import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, Result, Schema } from 'effect';
import { Yaml } from 'effect/encoding';
import { describe, expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeChannels = Schema.decodeUnknownOption(Schema.Struct({ channels: Schema.Array(Schema.String) }));
const containers = (graph: Parameters<Workspace['context']>[0]['graph'], project: string) => Option.exists(decodeChannels(graph.nodes[project]?.data.metadata), ({ channels }) => channels.includes('containers'));

// --- [FIXTURES] ------------------------------------------------------------------------

const member = (name: string, dependencies: object, targets: readonly string[] = ['install', 'test']) => ({ [`${name}/package.json`]: Formatter.formatJson({ name, private: true, ...dependencies, nx: { targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) } }) });

const test = Workspace.it.extend('rooted', { auto: true }, ({ workspace }) => {
    workspace.write({ 'nx.json': '{}', '.gitignore': '.cache/\n.bin/\n', 'package.json': Formatter.formatJson({ name: 'repository', private: true, workspaces: ['*'] }) });
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('a package depending on an engine client', () => {
    test.for([
        { client: 'a client itself', dependencies: { devDependencies: { testcontainers: '12.2.2' } }, opens: true },
        { client: 'a client reached through an optional dependency of an installed package', dependencies: { devDependencies: { adapter: '1.0.0' } }, opens: true },
        { client: 'no client', dependencies: { devDependencies: { vitest: '5.0.0' } }, opens: false },
    ])('opens the containers channel to every suite of the package for $client', async ({ dependencies, opens }, { workspace }) => {
        const graph = await workspace
            .write({
                'node_modules/adapter/package.json': '{ "name": "adapter", "optionalDependencies": { "@testcontainers/postgresql": "12.2.2" } }',
                'node_modules/@testcontainers/postgresql/package.json': '{ "name": "@testcontainers/postgresql", "dependencies": { "testcontainers": "12.2.2" } }',
                ...member('suite', dependencies),
            })
            .graph(docker);

        expect(containers(graph, 'suite')).toBe(opens);
        expect(['test', 'install'].map((target) => workspace.context({ graph, project: 'suite', target }).taskGraph?.dependencies[`suite:${target}`]?.map(({ id }) => id))).toStrictEqual([[], []]);
    });

    test('gains no target, whatever a target default would add to one', async ({ workspace }) => {
        const targetDefaults = Record.fromIterableWith(['test', 'explore', 'bench'], (target) => [target, { dependsOn: ['^build'] }]);
        const graph = await workspace.write({ 'nx.json': Formatter.formatJson({ targetDefaults }), ...member('suite', { devDependencies: { testcontainers: '12.2.2' } }, ['check']) }).graph(docker);

        expect(Record.keys(graph.nodes['suite']?.data.targets ?? {})).toStrictEqual(['check']);
    });

    test('is found again by the clients option and by an edit to its package.json', async ({ workspace }) => {
        workspace.write(member('suite', { devDependencies: { vitest: '5.0.0' } }));
        const unlisted = await workspace.graph(docker);
        const listed = await workspace.graph(docker, { clients: ['vitest'] });
        const edited = await workspace.write(member('suite', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect([unlisted, listed, edited].map((graph) => containers(graph, 'suite'))).toStrictEqual([false, true, true]);
    });

    test('is read from the last document of pnpm-lock.yaml with no package installed, through production links alone', async ({ workspace }) => {
        const lockfileVersion = '9.0';
        const version = '12.2.2';
        const adapter = '@testcontainers/postgresql';
        const snapshot = `${version}(supports-color@10.2.2)`;
        const client = { testcontainers: { specifier: version, version } };
        const link = (name: string) => ({ [name]: { specifier: 'workspace:*', version: `link:../${name}` } });
        const packages = { direct: { devDependencies: { [adapter]: { specifier: version, version: snapshot } } }, library: { dependencies: client }, linked: { devDependencies: link('library') }, tested: { devDependencies: client }, dependent: { dependencies: link('tested') } };
        const lockfile = Result.getOrThrow(
            Yaml.stringifyAll([
                { lockfileVersion, importers: { '.': { configDependencies: {} } } },
                { lockfileVersion, importers: { '.': {}, ...Record.mapKeys(packages, (name) => `packages/${name}`) }, snapshots: { [`${adapter}@${snapshot}`]: { dependencies: { testcontainers: version } }, [`testcontainers@${version}`]: {} } },
            ]),
        );
        const graph = await workspace.write({ 'package.json': '{ "name": "repository", "workspaces": ["packages/*"] }', 'pnpm-lock.yaml': lockfile, ...Record.fromIterableWith(Record.keys(packages), (name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, private: true })]) }).graph(docker);

        expect(Record.map(packages, (_, name) => containers(graph, name))).toStrictEqual({ direct: true, library: true, linked: true, tested: true, dependent: false });
    });
});
