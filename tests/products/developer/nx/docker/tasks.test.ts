import { rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { stderr } from 'node:process';
import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOSTED = {
    'project.json': Formatter.formatJson({ name: 'workspace', targets: { check: { command: 'true', cache: true } } }),
    'nx.json': '{}',
    '.gitignore': '.cache/\ntmp/\n',
    'node_modules/@testcontainers/postgresql/package.json': '{"name":"@testcontainers/postgresql","dependencies":{"testcontainers":"12.2.2"}}',
};
const SUITE = (folder: string, required: object, targets: readonly string[] = ['test']) => ({
    [`${folder}/project.json`]: Formatter.formatJson({ name: folder, targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) }),
    [`${folder}/package.json`]: Formatter.formatJson({ name: folder, private: true, ...required }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const homed = (home: string | undefined, cache?: string) => {
    vi.stubEnv('COLIMA_HOME', home);
    vi.stubEnv('COLIMA_PROFILE', undefined);
    vi.stubEnv('COLIMA_CACHE_HOME', home === undefined ? undefined : join(home, 'downloads'));
    vi.stubEnv('CACHE_DIR', cache);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('root project', () => {
    it.for([
        { home: 'inside the workspace', at: (root: string) => join(root, '.cache/colima') },
        { home: 'unset', at: () => undefined },
    ])('hashes a root task as a workspace without the plugin does, with COLIMA_HOME $home', async ({ at }, { workspace }) => {
        homed(at(workspace.root), join(workspace.root, '.cache'));
        workspace.write(HOSTED);

        const bare = await workspace.hashed({ graph: await workspace.graph({}), project: 'workspace', target: 'check' });

        await expect(workspace.hashed({ graph: await workspace.graph(docker), project: 'workspace', target: 'check' })).resolves.toBe(bare);
    });
});

describe('engine project', () => {
    it('holds Colima at a COLIMA_HOME inside the workspace, with clean depending on no task', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        const graph = await workspace.write(HOSTED).graph(docker);

        const { dependencies } = Workspace.taskGraph({ graph, projects: ['docker'], targets: ['serve', 'clean'] });

        expect([graph.nodes['docker']?.data.root, graph.nodes['docker']?.data.metadata, dependencies]).toStrictEqual(['.cache/colima', { technologies: ['docker'] }, { 'docker:serve': [], 'docker:clean': [] }]);
    });

    it.for([
        { home: 'unset', at: () => undefined },
        { home: 'empty', at: () => '' },
        { home: 'outside the workspace', at: () => join(tmpdir(), 'colima') },
    ])('confirms the service manager engine answers under CACHE_DIR, holding no clean target, with COLIMA_HOME $home', async ({ at }, { workspace }) => {
        homed(at(), join(workspace.root, '.cache'));
        const graph = await workspace.write(HOSTED).graph(docker);

        expect([graph.nodes['docker']?.data.root, graph.nodes['docker']?.data.targets?.['serve']?.options, Record.keys(graph.nodes['docker']?.data.targets ?? {})]).toStrictEqual(['.cache/docker', { command: 'docker version' }, ['serve']]);
    });

    it('infers no engine project when COLIMA_HOME points at the workspace root or neither env sits inside the workspace', async ({ workspace }) => {
        homed(workspace.root, join(tmpdir(), 'cache'));
        const atRoot = await workspace.write(HOSTED).graph(docker);
        homed(undefined, join(tmpdir(), 'cache'));
        const outside = await workspace.graph(docker);

        expect({
            atRoot: Record.values(atRoot.nodes).map((node) => [node.name, Record.keys(node.data.targets ?? {})]),
            outside: Record.values(outside.nodes).map((node) => [node.name, Record.keys(node.data.targets ?? {})]),
        }).toStrictEqual({ atRoot: [['workspace', ['check']]], outside: [['workspace', ['check']]] });
    });

    it('honors custom target names and emits zero docker tags', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        const graph = await workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { testcontainers: '12.2.2' } }) }).graph(docker, {
            serveTargetName: 'start-engine',
            cleanTargetName: 'prune-engine',
            upgradeTargetName: 'update-engine',
        });
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['suite'], targets: ['test'] });

        expect({
            engineTargets: Record.keys(graph.nodes['docker']?.data.targets ?? {}).toSorted(),
            suiteTags: (graph.nodes['suite']?.data.tags ?? []).filter((tag) => !tag.startsWith('npm:')),
            suiteTestDeps: dependencies['suite:test'],
        }).toStrictEqual({
            engineTargets: ['prune-engine', 'start-engine', 'update-engine'],
            suiteTags: [],
            suiteTestDeps: [{ id: 'docker:start-engine' }],
        });
    });
});

describe('engine edges', () => {
    it.for([
        { engine: 'Colima', at: (root: string) => join(root, '.cache/colima') },
        { engine: 'service manager', at: () => undefined },
    ])('serves the engine $engine holds directly before test and install targets of client packages without emitting docker tags or stub targets', async ({ at }, { workspace }) => {
        homed(at(workspace.root), join(workspace.root, '.cache'));
        workspace.write({
            ...HOSTED,
            ...SUITE('containers', { devDependencies: { '@testcontainers/postgresql': '12.2.2' } }),
            ...SUITE('stack', { dependencies: { '@pulumi/docker': '5.4.0' } }, ['install', 'test']),
            ...SUITE('unrelated', { devDependencies: { vitest: '4.1.0' } }),
            ...SUITE('bare', { devDependencies: { testcontainers: '12.2.2' } }, ['check']),
        });
        const graph = await workspace.graph(docker);
        const written = vi.spyOn(stderr, 'write');

        const tasks = Workspace.taskGraph({ graph, projects: ['containers', 'stack', 'unrelated'], targets: ['test', 'install'] });
        const tags = Record.values(graph.nodes).flatMap(({ data }) => (data.tags ?? []).filter((tag) => !tag.startsWith('npm:')));

        expect([tasks.dependencies, Record.keys(graph.nodes['bare']?.data.targets ?? {}), tags, written.mock.calls]).toStrictEqual([
            {
                'containers:test': [{ id: 'docker:serve' }],
                'stack:install': [{ id: 'docker:serve' }],
                'stack:test': [{ id: 'docker:serve' }],
                'unrelated:test': [],
                'docker:serve': [],
            },
            ['check'],
            [],
            [],
        ]);
    });

    it('resolves direct and transitive clients from multi-document pnpm-lock.yaml with zero node_modules reads and detects vitest/Pulumi targets', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        const lockfile = [
            '---',
            "lockfileVersion: '9.0'",
            'importers:',
            '  .:',
            '    configDependencies: {}',
            '---',
            "lockfileVersion: '9.0'",
            'importers:',
            '  .: {}',
            '  packages/db-tests:',
            '    devDependencies:',
            "      '@testcontainers/postgresql':",
            '        specifier: 12.2.2',
            '        version: 12.2.2(supports-color@10.2.2)',
            '  packages/helper:',
            '    dependencies:',
            '      testcontainers:',
            '        specifier: 12.2.2',
            '        version: 12.2.2',
            '  packages/via-helper:',
            '    devDependencies:',
            '      helper:',
            '        specifier: workspace:*',
            '        version: link:../helper',
            '  packages/dev-only-lib:',
            '    devDependencies:',
            '      testcontainers:',
            '        specifier: 12.2.2',
            '        version: 12.2.2',
            '  packages/downstream:',
            '    dependencies:',
            '      dev-only-lib:',
            '        specifier: workspace:*',
            '        version: link:../dev-only-lib',
            '  packages/infra:',
            '    dependencies:',
            "      '@pulumi/docker':",
            '        specifier: 5.4.0',
            '        version: 5.4.0',
            'snapshots:',
            "  '@testcontainers/postgresql@12.2.2(supports-color@10.2.2)':",
            '    dependencies:',
            '      testcontainers: 12.2.2',
            '  testcontainers@12.2.2: {}',
            "  '@pulumi/docker@5.4.0': {}",
            '',
        ].join('\n');
        const graph = await workspace
            .write({
                'nx.json': '{}',
                'package.json': '{"name":"root","workspaces":["packages/*"]}',
                'pnpm-lock.yaml': lockfile,
                'packages/db-tests/package.json': '{"name":"db-tests","private":true}',
                'packages/db-tests/vitest.config.ts': 'export default {};\n',
                'packages/helper/package.json': '{"name":"helper","private":true}',
                'packages/via-helper/package.json': '{"name":"via-helper","private":true,"nx":{"targets":{"test":{"command":"true"}}}}',
                'packages/dev-only-lib/package.json': '{"name":"dev-only-lib","private":true}',
                'packages/downstream/package.json': '{"name":"downstream","private":true,"nx":{"targets":{"test":{"command":"true"}}}}',
                'packages/infra/package.json': '{"name":"infra","private":true}',
                'packages/infra/Pulumi.json': '{"name":"infra","runtime":"nodejs"}',
            })
            .graph(docker);

        expect({
            dbTestDeps: graph.nodes['db-tests']?.data.targets?.['test']?.dependsOn,
            viaHelperDeps: graph.nodes['via-helper']?.data.targets?.['test']?.dependsOn,
            downstreamDeps: graph.nodes['downstream']?.data.targets?.['test']?.dependsOn,
            infraInstallDeps: graph.nodes['infra']?.data.targets?.['install']?.dependsOn,
            helperTargets: Record.keys(graph.nodes['helper']?.data.targets ?? {}),
            devOnlyTargets: Record.keys(graph.nodes['dev-only-lib']?.data.targets ?? {}),
        }).toStrictEqual({
            dbTestDeps: [{ projects: ['docker'], target: 'serve' }],
            viaHelperDeps: [{ projects: ['docker'], target: 'serve' }],
            downstreamDeps: undefined,
            infraInstallDeps: [{ projects: ['docker'], target: 'serve' }],
            helperTargets: [],
            devOnlyTargets: [],
        });
    });
});

describe('inference cache', () => {
    it('wires a package by the current client options with an unchanged workspace', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { vitest: '4.1.0' } }) });
        const bare = await workspace.graph(docker, { clients: [] });
        const opted = await workspace.graph(docker, { clients: ['vitest'] });

        expect([bare, opted].map((graph) => Workspace.taskGraph({ graph, projects: ['suite'], targets: ['test'] }).dependencies['suite:test'])).toStrictEqual([[], [{ id: 'docker:serve' }]]);
    });

    it('wires a package that gains an engine client after the last graph', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        await workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { vitest: '4.1.0' } }) }).graph(docker);

        const graph = await workspace.write(SUITE('suite', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect(Workspace.taskGraph({ graph, projects: ['suite'], targets: ['test'] }).dependencies['suite:test']).toStrictEqual([{ id: 'docker:serve' }]);
    });

    it('keeps upgrade inferred from Containerfile when Dockerfile is deleted on a warm graph', async ({ workspace }) => {
        await workspace.write({ ...HOSTED, 'app/project.json': '{"name":"app"}', 'app/Dockerfile': 'FROM alpine:3.24\n', 'app/Containerfile': 'FROM alpine:3.24\n' }).graph(docker);
        rmSync(join(workspace.root, 'app/Dockerfile'));

        const graph = await workspace.graph(docker);

        expect(graph.nodes['app']?.data.targets?.['upgrade']?.inputs).toContain('{workspaceRoot}/app/Containerfile');
    });
});
