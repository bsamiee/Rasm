import { execFileSync } from 'node:child_process';
import { readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { stderr } from 'node:process';
import docker from '@rasm/nx-docker';
import { clean } from '@rasm/nx/executors/clean';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Formatter, Function, Option, Record, String } from 'effect';
import { runCommands } from 'nx/src/executors/run-commands/run-commands.impl';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOSTED = {
    'project.json': Formatter.formatJson({ name: 'workspace', targets: { check: { command: 'true', cache: true } } }),
    'nx.json': Formatter.formatJson({
        targetDefaults: {
            '{test,install}': [
                {
                    filter: { projects: ['tag:docker'] },
                    dependsOn: ['...', { projects: ['docker'], target: 'serve', waitFor: 'ready', inputs: false }],
                },
            ],
        },
    }),
    '.config/mise.toml': '[tools]\n',
    '.gitignore': '.cache/\ntmp/\n',
    'node_modules/@testcontainers/postgresql/package.json': '{"name":"@testcontainers/postgresql","dependencies":{"testcontainers":"12.2.2"}}',
};
const SUITE = (folder: string, required: object, targets: readonly string[] = ['test']) => ({
    [`${folder}/project.json`]: Formatter.formatJson({ name: folder, targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) }),
    [`${folder}/package.json`]: Formatter.formatJson({ name: folder, private: true, ...required }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const reaped = (home: string) => execFileSync('sh', ['-c', 'if command -v flock > /dev/null 2>&1; then flock "$0" true; else lockf -k -s "$0" true; fi', join(home, 'reaper.lock')]);

const homed = (home: string | undefined, cache?: string) => {
    vi.stubEnv('COLIMA_HOME', home);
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
        { status: 'running', code: 0, steps: ['status', 'update', 'stop'] },
        { status: 'stopped', code: 1, steps: ['status', 'start', 'ssh', 'update', 'stop'] },
    ])('starts and sets the discard default on Colima only when the VM is stopped, and stops it once the lease ends, with status $status', async ({ code, steps }, { workspace }) => {
        const home = join(workspace.root, '.cache/colima');
        homed(home);
        Workspace.prependPath(join(workspace.root, '.cache/bin'), { colima: `printf '%s\\n' "$1" >> "$COLIMA_HOME/commands"\nif [ "$1" = status ]; then exit ${code}; fi`, docker: 'true' });
        const graph = await workspace.write(HOSTED).graph(docker);

        const { success } = await workspace.run({ graph, project: 'docker', target: 'upgrade--colima' });
        reaped(home);

        expect({ success, steps: readFileSync(join(home, 'commands'), 'utf-8').trimEnd().split('\n') }).toStrictEqual({ success: true, steps });
    });

    it('forwards the arguments a run states to colima start alone, on a stopped VM', async ({ workspace }) => {
        const home = join(workspace.root, '.cache/colima');
        homed(home);
        Workspace.prependPath(join(workspace.root, '.cache/bin'), { colima: `printf '%s\\n' "$*" >> "$COLIMA_HOME/commands"\nif [ "$1" = status ]; then exit 1; fi`, docker: 'true' });
        const graph = await workspace.write(HOSTED).graph(docker);

        const task = await workspace.execute(runCommands, { graph, project: 'docker', target: 'serve' }, { args: ['--verbose'] });
        await Effect.runPromise(Effect.callback<void>((resume) => task.onOutput((output) => Option.liftPredicate(output, String.includes('Docker Engine ready')).pipe(Option.match({ onNone: Function.constVoid, onSome: () => resume(Effect.void) })))));
        await task.kill();
        reaped(home);

        expect(readFileSync(join(home, 'commands'), 'utf-8').match(/^\S+(?=.* --verbose(?: |$))/gmu)).toStrictEqual(['start']);
    });

    it.for([
        { case: 'the default configuration', configuration: undefined, leased: true, steps: ['colima status', 'colima start', 'colima ssh', 'docker version', 'docker image', 'docker builder', 'docker ps', 'docker ps', 'docker network', 'colima stop'] },
        { case: 'configuration cache', configuration: 'cache', leased: false, steps: ['colima delete', 'colima prune'] },
    ])('runs $steps for clean under $case on a stopped VM', async ({ configuration, leased, steps }, { workspace }) => {
        const recorded = join(workspace.root, 'commands');
        homed(join(workspace.root, '.cache/colima'));
        Workspace.prependPath(join(workspace.root, '.cache/bin'), { colima: `printf 'colima %s\\n' "$1" >> '${recorded}'\nif [ "$1" = status ]; then exit 1; fi`, docker: `printf 'docker %s\\n' "$1" >> '${recorded}'` });
        const graph = await workspace.write(HOSTED).graph(docker);

        await workspace.execute(clean, { graph, project: 'docker', target: 'clean', configuration });
        Option.match(
            Option.liftPredicate(join(workspace.root, '.cache/colima'), () => leased),
            { onNone: Function.constVoid, onSome: reaped },
        );

        expect(readFileSync(recorded, 'utf-8').trimEnd().split('\n')).toStrictEqual(steps);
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

    it('honors custom target names and configurable bare tag', async ({ workspace }) => {
        homed(join(workspace.root, '.cache/colima'));
        const graph = await workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { testcontainers: '12.2.2' } }) }).graph(docker, {
            tag: 'engine',
            serveTargetName: 'start-engine',
            cleanTargetName: 'prune-engine',
        });

        expect([Record.keys(graph.nodes['docker']?.data.targets ?? {}).toSorted(), graph.nodes['suite']?.data.tags?.includes('engine'), graph.nodes['suite']?.data.tags?.includes('docker')]).toStrictEqual([['prune-engine', 'start-engine', 'upgrade', 'upgrade--colima'], true, false]);
    });
});

describe('engine clients', () => {
    it.for([
        { client: 'testcontainers named directly', required: { devDependencies: { testcontainers: '12.2.2' } }, tagged: true },
        { client: 'testcontainers through a module requiring it', required: { devDependencies: { '@testcontainers/postgresql': '12.2.2' } }, tagged: true },
        { client: '@pulumi/docker', required: { dependencies: { '@pulumi/docker': '5.4.0' } }, tagged: true },
        { client: 'no engine client', required: { devDependencies: { vitest: '4.1.0' } }, tagged: false },
    ])('tags a package requiring $client with bare docker tag: $tagged', async ({ required, tagged }, { workspace }) => {
        const graph = await workspace.write({ ...HOSTED, ...SUITE('suite', required) }).graph(docker);

        expect([graph.nodes['suite']?.data.tags?.includes('docker'), graph.nodes['suite']?.data.tags?.includes('host:docker')]).toStrictEqual([tagged, false]);
    });
});

describe('engine edges', () => {
    it.for([
        { engine: 'Colima', at: (root: string) => join(root, '.cache/colima'), edges: 'continuousDependencies' as const, edge: { id: 'docker:serve', waitFor: 'ready', inputs: false } },
        { engine: 'the service manager', at: () => undefined, edges: 'dependencies' as const, edge: { id: 'docker:serve' } },
    ])('serves the engine $engine holds before the test and install targets of each tagged package with no warning, adding no target', async ({ at, edges, edge }, { workspace }) => {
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

        expect([tasks[edges], Record.keys(graph.nodes['bare']?.data.targets ?? {}), written.mock.calls]).toStrictEqual([
            {
                'containers:test': [edge],
                'stack:install': [edge],
                'stack:test': [edge],
                'unrelated:test': [],
                'docker:serve': [],
            },
            ['check'],
            [],
        ]);
    });

    it('hashes a tagged suite alike whether Colima or the service manager holds the engine', async ({ workspace }) => {
        workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { testcontainers: '12.2.2' } }) });
        homed(undefined, join(workspace.root, '.cache'));
        const served = await workspace.hashed({ graph: await workspace.graph(docker), project: 'suite', target: 'test' });
        homed(join(workspace.root, '.cache/colima'), join(workspace.root, '.cache'));

        await expect(workspace.hashed({ graph: await workspace.graph(docker), project: 'suite', target: 'test' })).resolves.toBe(served);
    });
});

describe('inference cache', () => {
    it('tags a package by the current client options with an unchanged workspace', async ({ workspace }) => {
        workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { vitest: '4.1.0' } }) });
        const bare = await workspace.graph(docker, { clients: [] });
        const opted = await workspace.graph(docker, { clients: ['vitest'] });

        expect([bare, opted].map((graph) => graph.nodes['suite']?.data.tags?.includes('docker'))).toStrictEqual([false, true]);
    });

    it('tags a package that gains an engine client after the last graph', async ({ workspace }) => {
        await workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { vitest: '4.1.0' } }) }).graph(docker);

        const graph = await workspace.write(SUITE('suite', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect(graph.nodes['suite']?.data.tags).toContain('docker');
    });

    it('tags a package that joins the workspace after the last graph', async ({ workspace }) => {
        await workspace.write({ ...HOSTED, ...SUITE('suite', { devDependencies: { vitest: '4.1.0' } }) }).graph(docker);

        const graph = await workspace.write(SUITE('joined', { devDependencies: { testcontainers: '12.2.2' } })).graph(docker);

        expect(graph.nodes['joined']?.data.tags).toContain('docker');
    });

    it('keeps upgrade inferred from Dockerfile.dev when Dockerfile is deleted on a warm graph', async ({ workspace }) => {
        await workspace.write({ ...HOSTED, 'app/project.json': '{"name":"app"}', 'app/Dockerfile': 'FROM alpine:3.24\n', 'app/Dockerfile.dev': 'FROM alpine:3.24\n' }).graph(docker);
        rmSync(join(workspace.root, 'app/Dockerfile'));

        const graph = await workspace.graph(docker);

        expect(graph.nodes['app']?.data.targets?.['upgrade']?.inputs).toContain('{workspaceRoot}/app/Dockerfile.dev');
    });
});
