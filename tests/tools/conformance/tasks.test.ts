import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/tasks';
import { describe, expect, it, onTestFinished, vi } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = ({ options = {}, ...target }: Omit<TargetConfiguration<Readonly<Record<string, string>>>, 'executor'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', ...target, options: { command: 'true', ...options } });

const cleaned = (name: string, targets: Readonly<Record<string, TargetConfiguration>>, files?: readonly string[]) =>
    project(name, { targets: { clean: { executor: 'nx:noop', dependsOn: [{ target: 'clean--*', params: 'forward' }] }, 'clean--tool': { executor: '@rasm/nx:clean', options: { targets: Object.keys(targets) } }, ...targets } }, files);

const tool = (data: Omit<ProjectConfiguration, 'root'> = {}) => project('tool', { metadata: { js: { packageName: '@rasm/tool' } }, ...data }, ['executor.ts']);

const owned = (inputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({ ...run({ cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] }), executor: '@rasm/tool:run' });

const checked = (...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { projects, files: { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': 'generated/\n' } });

const stubbed = (variable: string, value: string) => {
    vi.stubEnv(variable, value);
    onTestFinished(() => {
        vi.unstubAllEnvs();
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tasks', () => {
    it('accepts ignored cached outputs apart under every configuration, a clean target, a cached task hashing its workspace executor, timestamps and machine folder names inside relative paths, and machine paths in projects no cached task hashes or in inputs of uncached targets', async () => {
        stubbed('RASM_CONFORMANCE_MODE', 'ci');
        const lib = cleaned(
            'lib',
            {
                'build--tsc': run({ cache: true, inputs: ['{projectRoot}/**/*', { env: 'RASM_CONFORMANCE_MODE' }], outputs: ['{workspaceRoot}/.artifacts/tsc/{projectName}'], options: { cwd: '{projectRoot}', scratch: `.cache${tmpdir()}` }, configurations: { release: { command: 'echo 2001-01-01T00:00:00Z' } } }),
                'pack--pnpm': run({ cache: true, outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { preview: { out: 'dist/preview' } }, dependsOn: ['build--tsc'] }),
                'codegen--tool': owned(['default', { input: 'default', projects: ['tool'] }]),
                serve: run({ inputs: [`${homedir()}/serve.js`] }),
            },
            ['src/index.ts'],
        );
        const host = project('host', { targets: { install: run({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }), clean: run() } });

        await expect(checked(lib, host, tool())).resolves.toStrictEqual([]);
    });

    it('accepts cached outputs in sibling folders sharing a name prefix and a path leaving its project for another workspace folder', async () => {
        const lib = cleaned('lib', {
            'build--tsc': run({ cache: true, inputs: ['{projectRoot}/../shared/**'], outputs: ['{workspaceRoot}/.artifacts/tsc/lib'], options: { command: 'node ../../tools/build.js' } }),
            'check--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
        });

        await expect(checked(lib)).resolves.toStrictEqual([]);
    });

    it('reports two cached targets writing one folder as each holding the other, and a cached target writing the workspace root as holding every other cached output inside the workspace', async () => {
        const rows = [
            'lib | lib:build--tsc writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib of lib:check--tsc',
            'lib | lib:check--tsc writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib of lib:build--tsc',
            'root | root:build--tsc writes ., which git does not ignore',
            'root | root:build--tsc writes ., which holds .artifacts/tsc/lib of lib:build--tsc',
            'root | root:build--tsc writes ., which holds .artifacts/tsc/lib of lib:check--tsc',
            'lib | lib:check--tsc writes ../escaped outside the workspace',
        ];
        const lib = cleaned('lib', { 'build--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }), 'check--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib', '{workspaceRoot}/../../escaped'] }) });

        expect(reported(await checked(lib, project('root', { root: '.', targets: { clean: { executor: 'nx:noop' }, 'clean--tsc': { executor: '@rasm/nx:clean', options: { targets: ['build--tsc'] } }, 'build--tsc': run({ cache: true, outputs: ['{projectRoot}'] }) } })), rows)).toStrictEqual(rows);
    });

    it('reports a cached clean task and a cached task depending on clean', async () => {
        const rows = ['cache | cache:clean--tool is cached and runs or depends on a @rasm/nx:clean task', 'lib | lib:build--tsc is cached and runs or depends on a @rasm/nx:clean task'];
        const cache = project('cache', { targets: { 'clean--tool': { executor: '@rasm/nx:clean', cache: true, options: { targets: [] } } } });

        expect(reported(await checked(cleaned('lib', { 'build--tsc': run({ cache: true, dependsOn: ['clean'] }) }), cache), rows)).toStrictEqual(rows);
    });

    it('reports cached outputs git tracks under a configuration or where .nxignore alone ignores them, cached outputs holding another cached output from the literal folder of each glob, an output outside the workspace, and a cached target no clean target names', async () => {
        const rows = [
            'lib | lib:build--tsc:inplace writes libs/lib/src, which git does not ignore',
            'lib | lib:codegen--tsc writes libs/lib/generated, which git does not ignore',
            'lib | lib:build--tsc writes ../escaped outside the workspace',
            'lib | lib:build--tsc:inplace writes ../escaped outside the workspace',
            'lib | lib:check--tsc writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/packed of lib:pack--tsc',
            'lib | lib:emit--tsc writes .artifacts/emit, which holds .artifacts/emit/docs of lib:docs--tsc',
            'bare | bare:build--tsc is cached and declares outputs no @rasm/nx:clean target of bare names',
        ];
        const lib = cleaned(
            'lib',
            {
                'build--tsc': run({ cache: true, outputs: ['{projectRoot}/{options.out}', '{workspaceRoot}/../../escaped'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }),
                'check--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }),
                'pack--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'] }),
                'codegen--tsc': run({ cache: true, outputs: ['{projectRoot}/generated'] }),
                'emit--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                'docs--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/docs'] }),
            },
            ['src/index.ts'],
        );

        expect(reported(await checked(lib, project('bare', { targets: { 'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist'] }) } })), rows)).toStrictEqual(rows);
    });

    it('reports a machine path in the configuration of a project a cached task hashes or in cached inputs, a path outside the workspace in a cached target, hashed variables naming this machine or a path outside the workspace, and a cached task hashing no file of its workspace executor', async () => {
        stubbed('RASM_CONFORMANCE_TOOL', `node ${homedir()}/bin/tool`);
        stubbed('RASM_CONFORMANCE_PREFIX', '/opt/rasm');
        const rows = [
            'lib | lib:codegen--tool runs an executor of tool and hashes no file of tool',
            'lib | lib:codegen--env runs an executor of tool and hashes no file of tool',
            'lib | lib:build--tsc hashes ../shared/** outside the workspace',
            `lib | lib:build--tsc.inputs.2.runtime holds ${homedir()}/bin/tsc --version, which names a folder of this machine`,
            `lib | lib:build--tsc.options.cwd holds ${tmpdir()}, which names a folder of this machine`,
            `lib | lib:build--tsc.options.scratch holds ${realpathSync(tmpdir())}, which names a folder of this machine`,
            `lib | lib:build--tsc runs in ${tmpdir()} outside the workspace`,
            `lib | lib:build--tsc:release runs in ${tmpdir()} outside the workspace`,
            `lib | lib:serve.options.command holds node ${homedir()}/serve.js`,
            `tool | tool.namedInputs.scratch.0 holds ${tmpdir()}/**`,
            `tool | tool:serve.options.command holds node ${homedir()}/serve.js`,
            `lib | lib:build--tsc hashes RASM_CONFORMANCE_TOOL=node ${homedir()}/bin/tool, which names a folder of this machine`,
            'lib | lib:build--tsc hashes RASM_CONFORMANCE_PREFIX=/opt/rasm, which names a folder of this machine',
        ];
        const lib = cleaned('lib', {
            'build--tsc': run({
                cache: true,
                inputs: ['{workspaceRoot}/../shared/**', { input: 'default', projects: ['tool'] }, { runtime: `${homedir()}/bin/tsc --version` }, { env: 'RASM_CONFORMANCE_TOOL' }, { env: 'RASM_CONFORMANCE_PREFIX' }],
                outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                options: { cwd: tmpdir(), scratch: realpathSync(tmpdir()) },
                configurations: { release: {} },
            }),
            'codegen--tool': owned(['default']),
            'codegen--env': { ...owned(['default', { input: 'environment', projects: ['tool'] }]), outputs: [] },
            serve: run({ options: { command: `node ${homedir()}/serve.js` } }),
        });
        const used = tool({ namedInputs: { scratch: [`${tmpdir()}/**`], environment: [{ env: 'RASM_CONFORMANCE_MODE' }] }, targets: { serve: run({ options: { command: `node ${homedir()}/serve.js` } }) } });

        expect(reported(await checked(lib, used), rows)).toStrictEqual(rows);
    });
});
