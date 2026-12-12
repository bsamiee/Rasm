import { execFileSync, spawn } from 'node:child_process';
import { readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pid, stderr } from 'node:process';
import docker from '@rasm/nx-docker';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record } from 'effect';
import { runCommands } from 'nx/src/executors/run-commands/run-commands.impl';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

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
    '.gitignore': '.cache/\ntmp/\n',
    'node_modules/@testcontainers/postgresql/package.json': '{"name":"@testcontainers/postgresql","dependencies":{"testcontainers":"12.2.2"}}',
};
const SUITE = (folder: string, required: object, targets: readonly string[] = ['test']) => ({
    [`${folder}/project.json`]: Formatter.formatJson({ name: folder, targets: Record.fromEntries(targets.map((target) => [target, { command: 'true' }] as const)) }),
    [`${folder}/package.json`]: Formatter.formatJson({ name: folder, private: true, ...required }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const reaped = (home: string) => execFileSync('flock', ['--timeout', '5', join(home, '_nx/default/reaper.lock'), 'true']);

const homed = (home: string | undefined, cache?: string) => {
    vi.stubEnv('COLIMA_HOME', home);
    vi.stubEnv('COLIMA_PROFILE', undefined);
    vi.stubEnv('COLIMA_CACHE_HOME', home === undefined ? undefined : join(home, 'downloads'));
    vi.stubEnv('CACHE_DIR', cache);
};

const serving = async (workspace: Workspace, graph: Awaited<ReturnType<Workspace['graph']>>, args: readonly string[] = []) => {
    const task = await workspace.execute(runCommands, { graph, project: 'docker', target: 'serve' }, { args });
    await Effect.runPromise(
        Effect.callback<void, Error>((resume) => {
            task.onOutput((output) => {
                if (output.includes('Docker Engine ready')) {
                    resume(Effect.void);
                }
            });
            task.onExit((code, output) => resume(Effect.fail(new Error(`Colima exited before readiness (${code})\n${output}`))));
        }),
    );
    return task;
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
        { status: 'already running', code: 0, workload: '', steps: ['status', 'update'] },
        { status: 'started by Nx', code: 1, workload: '', steps: ['status', 'start', 'update', 'stop'] },
        { status: 'started by Nx with an unrelated container', code: 1, workload: 'true false', steps: ['status', 'start', 'update'] },
    ])('preserves running workloads when updating a VM $status', async ({ code, workload, steps }, { workspace }) => {
        const home = join(workspace.root, '.cache/colima');
        homed(home);
        Workspace.prependPath(join(workspace.root, '.cache/bin'), {
            colima: `printf '%s\\n' "$1" >> "$COLIMA_HOME/commands"\nif [ "$1" = status ]; then exit ${code}; fi`,
            docker: `if [ "$3" = container ]; then printf '%s\\n' ${workload}; fi`,
        });
        const graph = await workspace.write(HOSTED).graph(docker);

        const { success } = await workspace.run({ graph, project: 'docker', target: 'upgrade--colima' });
        reaped(home);

        expect({ success, steps: readFileSync(join(home, 'commands'), 'utf-8').trimEnd().split('\n') }).toStrictEqual({ success: true, steps });
    });

    it('shares one VM across overlapping runs and holds the isolated socket until the last run exits', async ({ workspace }) => {
        const home = join(workspace.root, '.cache/colima');
        homed(home);
        vi.stubEnv('DOCKER_CONTEXT', 'unrelated');
        Workspace.prependPath(join(workspace.root, '.cache/bin'), {
            colima: `printf '%s %s\\n' "$DOCKER_CONFIG" "$*" >> "$COLIMA_HOME/commands"
case "$1" in
  status) test -e "$COLIMA_HOME/socket-ready" ;;
  start) touch "$COLIMA_HOME/socket-ready" ;;
  stop) rm "$COLIMA_HOME/socket-ready" ;;
esac`,
            docker: '[ -z "${DOCKER_CONTEXT:-}" ] && [ "$2" = "unix://$COLIMA_HOME/default/docker.sock" ]',
        });
        const graph = await workspace.write(HOSTED).graph(docker);

        await using tasks = new AsyncDisposableStack();
        const first = await serving(workspace, graph, ['--verbose']);
        tasks.defer(() => first.kill());
        const owner = spawn('cat', [], { stdio: ['pipe', 'ignore', 'ignore'] });
        tasks.defer(() => {
            owner.kill();
        });
        expect(owner.pid).toBeTypeOf('number');
        vi.stubEnv('NX_INVOCATION_ANCESTOR_PIDS', `${pid},${owner.pid}`);
        const second = await serving(workspace, graph);
        tasks.defer(() => second.kill());
        const { success: upgraded } = await workspace.run({ graph, project: 'docker', target: 'upgrade--colima' });
        await expect(workspace.execute(clean, { graph, project: 'docker', target: 'clean', configuration: 'cache' })).rejects.toThrow(/reset exited 75$/u);
        await first.kill();
        expect(readFileSync(join(home, 'commands'), 'utf-8')).not.toContain(' stop ');
        owner.kill('SIGKILL');
        await expect(second.getResults()).resolves.toMatchObject({ code: 0 });
        await tasks.disposeAsync();
        reaped(home);

        const commands = readFileSync(join(home, 'commands'), 'utf-8').trimEnd().split('\n');
        const ctx = join(home, '_nx', 'default', 'docker');
        expect({ upgraded, commands }).toStrictEqual({
            upgraded: false,
            commands: [`${ctx} status --profile=default`, expect.stringContaining(' --verbose --activate=false '), `${ctx} status --profile=default`, `${ctx} stop --profile=default`],
        });
    });

    it.for([
        { case: 'default configuration', configuration: undefined, leased: true, steps: ['colima status', 'colima start', 'docker version', 'docker image', 'docker builder', 'docker container', 'docker container', 'docker network', 'docker volume', 'colima stop'] },
        { case: 'configuration cache', configuration: 'cache', leased: false, steps: ['colima delete', 'colima prune'] },
    ])('runs $steps for clean under $case on a stopped VM', async ({ configuration, leased, steps }, { workspace }) => {
        const recorded = join(workspace.root, 'commands');
        homed(join(workspace.root, '.cache/colima'));
        Workspace.prependPath(join(workspace.root, '.cache/bin'), { colima: `test -d "$COLIMA_HOME" || exit 1\nprintf 'colima %s\\n' "$1" >> '${recorded}'\nif [ "$1" = status ]; then exit 1; fi`, docker: `printf 'docker %s\\n' "$3" >> '${recorded}'` });
        const graph = await workspace.write(HOSTED).graph(docker);

        await workspace.execute(clean, { graph, project: 'docker', target: 'clean', configuration });
        if (leased) {
            reaped(join(workspace.root, '.cache/colima'));
        }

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
        { client: 'no engine client', required: { devDependencies: { vitest: '4.1.0' } }, tagged: false },
    ])('tags a package requiring $client with bare docker tag: $tagged', async ({ required, tagged }, { workspace }) => {
        const graph = await workspace.write({ ...HOSTED, ...SUITE('suite', required) }).graph(docker);

        expect([graph.nodes['suite']?.data.tags?.includes('docker'), graph.nodes['suite']?.data.tags?.includes('host:docker')]).toStrictEqual([tagged, false]);
    });
});

describe('engine edges', () => {
    it.for([
        { engine: 'Colima', at: (root: string) => join(root, '.cache/colima'), edges: 'continuousDependencies' as const, edge: { id: 'docker:serve', waitFor: 'ready', inputs: false } },
        { engine: 'service manager', at: () => undefined, edges: 'dependencies' as const, edge: { id: 'docker:serve' } },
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

    it('keeps upgrade inferred from Dockerfile.dev when Dockerfile is deleted on a warm graph', async ({ workspace }) => {
        await workspace.write({ ...HOSTED, 'app/project.json': '{"name":"app"}', 'app/Dockerfile': 'FROM alpine:3.24\n', 'app/Dockerfile.dev': 'FROM alpine:3.24\n' }).graph(docker);
        rmSync(join(workspace.root, 'app/Dockerfile'));

        const graph = await workspace.graph(docker);

        expect(graph.nodes['app']?.data.targets?.['upgrade']?.inputs).toContain('{workspaceRoot}/app/Dockerfile.dev');
    });
});
