import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const member = (name: string, dependencies: object, targets: readonly string[] = ['install', 'test']) => ({ [`${name}/package.json`]: Formatter.formatJson({ name, private: true, ...dependencies, nx: { targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) } }) });
const decodeChannels = Schema.decodeUnknownOption(Schema.Struct({ channels: Schema.Array(Schema.String) }));

const test = Workspace.it
    .extend('rooted', { auto: true }, ({ workspace }) => {
        vi.stubEnv('COLIMA_HOME', join(workspace.root, '.cache/colima'));
        vi.stubEnv('COLIMA_CACHE_HOME', undefined);
        workspace.write({ 'nx.json': '{}', '.gitignore': '.cache/\n.bin/\n', 'package.json': Formatter.formatJson({ name: 'repository', private: true, workspaces: ['*'] }) });
    })
    .extend(
        'dependencies',
        ({ workspace }) =>
            (graph: Parameters<typeof workspace.context>[0]['graph'], project: string, target: string) =>
                workspace.context({ graph, project, target }).taskGraph?.dependencies[`${project}:${target}`]?.map(({ id }) => id),
    )
    .extend(
        'containers',
        ({ workspace }) =>
            (graph: Parameters<typeof workspace.context>[0]['graph'], project: string, target: string) =>
                Option.exists(decodeChannels(graph.nodes[project]?.data.targets?.[target]?.options), ({ channels }) => channels.includes('containers')),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('a package depending on an engine client', () => {
    test.for([
        { client: 'a client itself', dependencies: { devDependencies: { testcontainers: '12.2.2' } }, opens: true },
        { client: 'a client reached through an optional dependency of an installed package', dependencies: { devDependencies: { adapter: '1.0.0' } }, opens: true },
        { client: 'no client', dependencies: { devDependencies: { vitest: '5.0.0' } }, opens: false },
    ])('opens the containers channel to tests alone for $client, with or without a workspace Colima', async ({ dependencies: stated, opens }, { workspace, containers, dependencies }) => {
        const colima = await workspace
            .write({
                'node_modules/adapter/package.json': '{ "name": "adapter", "optionalDependencies": { "@testcontainers/postgresql": "12.2.2" } }',
                'node_modules/@testcontainers/postgresql/package.json': '{ "name": "@testcontainers/postgresql", "dependencies": { "testcontainers": "12.2.2" } }',
                ...member('suite', stated),
            })
            .graph(docker);
        vi.stubEnv('COLIMA_HOME', undefined);
        const system = await workspace.graph(docker);

        expect([colima, system].flatMap((graph) => ['test', 'install'].map((target) => containers(graph, 'suite', target)))).toStrictEqual([opens, false, opens, false]);
        expect([colima, system].flatMap((graph) => ['test', 'install'].map((target) => dependencies(graph, 'suite', target)))).toStrictEqual([[], [], [], []]);
    });

    test('opens the containers channel to the tests a root config discovers, declared by no manifest or own config, when its devDependencies reach a client', async ({ workspace, containers }) => {
        const graph = await workspace.write(member('suite', { devDependencies: { testcontainers: '12.2.2' } }, [])).graph(docker);

        expect(containers(graph, 'suite', 'test')).toBe(true);
    });

    test('gains no test target when only its dependencies reach a client', async ({ workspace }) => {
        const graph = await workspace.write(member('suite', { dependencies: { testcontainers: '12.2.2' } }, ['check'])).graph(docker);

        expect(Record.keys(graph.nodes['suite']?.data.targets ?? {})).toStrictEqual(['check']);
    });

    test('is found again by the clients option and by an edit to its package.json', async ({ workspace, containers }) => {
        workspace.write(member('suite', { devDependencies: { vitest: '5.0.0' } }));
        const unlisted = await workspace.graph(docker);
        const listed = await workspace.graph(docker, { clients: ['vitest'] });
        const edited = await workspace.write(member('suite', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect([unlisted, listed, edited].map((graph) => containers(graph, 'suite', 'test'))).toStrictEqual([false, true, true]);
    });

    test('is read from the last document of pnpm-lock.yaml with no package installed, through production links alone', async ({ workspace, containers }) => {
        const tested = { targets: { test: { command: 'true' } } };
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repository", "workspaces": ["packages/*"] }',
                'pnpm-lock.yaml': `---
lockfileVersion: '9.0'
importers:
  .:
    configDependencies: {}
---
lockfileVersion: '9.0'
importers:
  .: {}
  packages/direct:
    devDependencies:
      '@testcontainers/postgresql':
        specifier: 12.2.2
        version: 12.2.2(supports-color@10.2.2)
  packages/library:
    dependencies:
      testcontainers:
        specifier: 12.2.2
        version: 12.2.2
  packages/linked:
    devDependencies:
      library:
        specifier: workspace:*
        version: link:../library
  packages/tested:
    devDependencies:
      testcontainers:
        specifier: 12.2.2
        version: 12.2.2
  packages/dependent:
    dependencies:
      tested:
        specifier: workspace:*
        version: link:../tested
snapshots:
  '@testcontainers/postgresql@12.2.2(supports-color@10.2.2)':
    dependencies:
      testcontainers: 12.2.2
  testcontainers@12.2.2: {}
`,
                'packages/direct/vitest.config.ts': 'export default {};\n',
                ...Record.fromIterableWith(['direct', 'library'], (name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, private: true })]),
                ...Record.fromIterableWith(['linked', 'tested', 'dependent'], (name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, private: true, nx: tested })]),
            })
            .graph(docker);

        expect(Record.fromIterableWith(['direct', 'linked', 'tested', 'dependent'], (name) => [name, containers(graph, name, 'test')])).toStrictEqual({ direct: true, linked: true, tested: true, dependent: false });
        expect(graph.nodes['library']?.data.targets).toStrictEqual({});
    });
});

describe('clean of a workspace Colima', () => {
    test.for([
        { machine: 'running', status: 0, configuration: undefined, ran: ['colima status', 'docker system prune --all --force'] },
        { machine: 'stopped', status: 1, configuration: undefined, ran: ['colima status'] },
        { machine: 'running', status: 0, configuration: 'cache', ran: ['colima delete --data --force', 'colima prune --force'] },
    ])('runs $ran on a $machine machine under configuration $configuration, starting none', async ({ status, configuration, ran }, { workspace, dependencies }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        vi.stubEnv('COLIMA_CACHE_HOME', join(workspace.root, '.cache/downloads'));
        const recorded = join(workspace.root, '.cache/commands');
        const graph = await workspace.write({ '.cache/commands': '' }).graph(docker);
        workspace.commands({ colima: `echo "colima $*" >> '${recorded}'\n[ "$1" != status ] || exit ${status}`, docker: `echo "docker $*" >> '${recorded}'` });

        await workspace.execute(clean, { graph, project: 'docker', target: 'clean', configuration });

        expect(readFileSync(recorded, 'utf-8').split('\n').slice(0, -1)).toStrictEqual(ran);
        expect(dependencies(graph, 'docker', 'clean')).toStrictEqual([]);
    });
});
