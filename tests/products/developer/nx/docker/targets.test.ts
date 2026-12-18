import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const member = (name: string, dependencies: object, targets: readonly string[] = ['install', 'test']) => ({ [`${name}/package.json`]: Formatter.formatJson({ name, private: true, ...dependencies, nx: { targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) } }) });

const test = Workspace.it
    .extend('rooted', { auto: true }, ({ workspace }) => {
        vi.stubEnv('COLIMA_HOME', join(workspace.root, '.cache/colima'));
        vi.stubEnv('COLIMA_CACHE_HOME', undefined);
        vi.stubEnv('CACHE_DIR', join(workspace.root, '.cache'));
        workspace.write({ 'nx.json': '{}', '.gitignore': '.cache/\n.bin/\n', 'package.json': Formatter.formatJson({ name: 'repository', private: true, workspaces: ['*'] }) });
    })
    .extend(
        'dependencies',
        ({ workspace }) =>
            (graph: Parameters<typeof workspace.context>[0]['graph'], project: string, target: string) =>
                workspace.context({ graph, project, target }).taskGraph?.dependencies[`${project}:${target}`]?.map(({ id }) => id),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('a package depending on an engine client', () => {
    test.for([
        { client: 'a client itself', dependencies: { devDependencies: { testcontainers: '12.2.2' } }, starts: ['docker:serve'] },
        { client: 'an installed package that depends on a client', dependencies: { devDependencies: { '@testcontainers/postgresql': '12.2.2' } }, starts: ['docker:serve'] },
        { client: 'no client', dependencies: { devDependencies: { vitest: '5.0.0' } }, starts: [] },
    ])('starts only a workspace Colima VM before tests and installs for $client', async ({ dependencies: stated, starts }, { workspace, dependencies }) => {
        const colima = await workspace.write({ 'node_modules/@testcontainers/postgresql/package.json': '{ "name": "@testcontainers/postgresql", "dependencies": { "testcontainers": "12.2.2" } }', ...member('suite', stated) }).graph(docker);
        vi.stubEnv('COLIMA_HOME', undefined);
        const system = await workspace.graph(docker);

        expect(['test', 'install'].map((target) => dependencies(colima, 'suite', target))).toStrictEqual([starts, starts]);
        expect(['test', 'install'].map((target) => dependencies(system, 'suite', target))).toStrictEqual([[], []]);
    });

    test('starts docker:serve before the tests a root config discovers, declared by no manifest or own config, when its devDependencies reach a client', async ({ workspace, dependencies }) => {
        const graph = await workspace.write(member('suite', { devDependencies: { testcontainers: '12.2.2' } }, [])).graph(docker);

        expect(dependencies(graph, 'suite', 'test')).toStrictEqual(['docker:serve']);
    });

    test('gains no test target when only its dependencies reach a client', async ({ workspace }) => {
        const graph = await workspace.write(member('suite', { dependencies: { testcontainers: '12.2.2' } }, ['check'])).graph(docker);

        expect(Record.keys(graph.nodes['suite']?.data.targets ?? {})).toStrictEqual(['check']);
    });

    test('is found again by the clients option and by an edit to its package.json', async ({ workspace, dependencies }) => {
        workspace.write(member('suite', { devDependencies: { vitest: '5.0.0' } }));
        const unlisted = await workspace.graph(docker);
        const listed = await workspace.graph(docker, { clients: ['vitest'] });
        const edited = await workspace.write(member('suite', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect([unlisted, listed, edited].map((graph) => dependencies(graph, 'suite', 'test'))).toStrictEqual([[], ['docker:serve'], ['docker:serve']]);
    });

    test('is read from the last document of pnpm-lock.yaml with no package installed, through production links alone', async ({ workspace, dependencies }) => {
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
  packages/infra:
    dependencies:
      '@pulumi/docker':
        specifier: 5.4.0
        version: 5.4.0
snapshots:
  '@testcontainers/postgresql@12.2.2(supports-color@10.2.2)':
    dependencies:
      testcontainers: 12.2.2
  testcontainers@12.2.2: {}
  '@pulumi/docker@5.4.0': {}
`,
                'packages/direct/vitest.config.ts': 'export default {};\n',
                'packages/infra/Pulumi.json': '{ "name": "infra", "runtime": "nodejs" }',
                ...Record.fromIterableWith(['direct', 'library', 'infra'], (name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, private: true })]),
                ...Record.fromIterableWith(['linked', 'tested', 'dependent'], (name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, private: true, nx: tested })]),
            })
            .graph(docker);

        expect({ direct: dependencies(graph, 'direct', 'test'), linked: dependencies(graph, 'linked', 'test'), tested: dependencies(graph, 'tested', 'test'), dependent: dependencies(graph, 'dependent', 'test'), infra: dependencies(graph, 'infra', 'install') }).toStrictEqual({
            direct: ['docker:serve'],
            linked: ['docker:serve'],
            tested: ['docker:serve'],
            dependent: [],
            infra: ['docker:serve'],
        });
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
