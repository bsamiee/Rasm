import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, Schema } from 'effect';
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
        { client: 'a module of a client', dependencies: { optionalDependencies: { '@testcontainers/postgresql': '12.2.2' } }, opens: true },
        { client: 'no client', dependencies: { devDependencies: { vitest: '5.0.0' } }, opens: false },
    ])('opens the containers channel to every suite of the package for $client', async ({ dependencies, opens }, { workspace }) => {
        const graph = await workspace.write(member('suite', dependencies)).graph(docker);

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
});
