import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/tasks/rule';
import { describe, expect, it, vi } from 'vitest';
import { reported } from '#/workspace';

// --- [CONSTANTS] ----------------------------------------------------------------------

const IGNORED = { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': 'generated/\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = ({ options = {}, ...target }: Omit<TargetConfiguration<Readonly<Record<string, string>>>, 'executor'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', ...target, options: { command: 'true', ...options } });

const cleaned = (targets: Readonly<Record<string, TargetConfiguration>>) => ({ clean: { executor: '@rasm/nx:clean' }, ...targets });

const tool = (data: Omit<ProjectConfiguration, 'root'> = {}) => ({ metadata: { js: { packageName: '@rasm/tool' } }, projectFiles: ['executor.ts'], ...data });

const aggregate = (name: string): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }] });

const owned = (inputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({ ...run({ cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] }), executor: '@rasm/tool:run' });

const checked = reported(rule, undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tasks', () => {
    it('accepts ignored cached outputs apart under every configuration, a merged clean target, a cached task hashing its workspace executor, timestamps and machine folder names inside relative paths, and machine paths in projects no cached task hashes or in inputs of uncached targets', async () => {
        vi.stubEnv('RASM_CONFORMANCE_MODE', 'ci');
        const lib = {
            targets: cleaned({
                build: run({ cache: true, inputs: ['{projectRoot}/**/*', { env: 'RASM_CONFORMANCE_MODE' }], outputs: ['{workspaceRoot}/.artifacts/tsc/{projectName}'], options: { cwd: '{projectRoot}', scratch: `.cache${tmpdir()}` }, configurations: { release: { command: 'echo 2001-01-01T00:00:00Z' } } }),
                pack: run({ cache: true, outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { preview: { out: 'dist/preview' } }, dependsOn: ['build'] }),
                codegen: owned(['default', { input: 'default', projects: ['tool'] }]),
                serve: run({ inputs: [`${homedir()}/serve.js`] }),
            }),
            projectFiles: ['src/index.ts'],
        };

        await expect(checked({ files: IGNORED, projects: { lib, host: { targets: { install: run({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }), clean: run() } }, tool: tool() } }, [])).resolves.toStrictEqual([]);
    });

    it('accepts cached outputs in sibling folders sharing a name prefix and a path leaving its project for another workspace folder', async () => {
        const lib = {
            targets: cleaned({
                build: run({ cache: true, inputs: ['{projectRoot}/../shared/**'], outputs: ['{workspaceRoot}/.artifacts/tsc/lib'], options: { command: 'node ../../tools/build.js' } }),
                check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
            }),
        };

        await expect(checked({ files: IGNORED, projects: { lib } }, [])).resolves.toStrictEqual([]);
    });

    it('reports two cached targets writing one folder as each holding the other, and a cached target writing the workspace root as holding every other cached output inside the workspace', async () => {
        const rows = [
            'lib | lib:build writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib of lib:check',
            'lib | lib:check writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib of lib:build',
            'root | root:build writes ., which git does not ignore',
            'root | root:build writes ., which holds .artifacts/tsc/lib of lib:build',
            'root | root:build writes ., which holds .artifacts/tsc/lib of lib:check',
            'lib | lib:check writes ../escaped outside the workspace',
        ];
        const lib = { targets: cleaned({ build: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }), check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib', '{workspaceRoot}/../../escaped'] }) }) };

        await expect(checked({ files: IGNORED, projects: { lib, root: { root: '.', targets: cleaned({ build: run({ cache: true, outputs: ['{projectRoot}'] }) }) } } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports a cached clean task and a cached task depending on clean', async () => {
        const rows = ['cache | cache:clean is cached and runs or depends on a @rasm/nx:clean task', 'lib | lib:build is cached and runs or depends on a @rasm/nx:clean task'];

        await expect(checked({ files: IGNORED, projects: { lib: { targets: cleaned({ build: run({ cache: true, outputs: [], dependsOn: ['clean'] }) }) }, cache: { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } } } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports cached outputs git tracks under a configuration or where .nxignore alone ignores them, cached outputs holding another cached output from the literal folder of each glob, and an output outside the workspace', async () => {
        const rows = [
            'lib | lib:build:inplace writes libs/lib/src, which git does not ignore',
            'lib | lib:codegen writes libs/lib/generated, which git does not ignore',
            'lib | lib:build writes ../escaped outside the workspace',
            'lib | lib:build:inplace writes ../escaped outside the workspace',
            'lib | lib:check writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/packed of lib:pack',
            'lib | lib:emit writes .artifacts/emit, which holds .artifacts/emit/docs of lib:docs',
        ];
        const lib = {
            targets: cleaned({
                build: run({ cache: true, outputs: ['{projectRoot}/{options.out}', '{workspaceRoot}/../../escaped'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }),
                check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib', '{workspaceRoot}/.artifacts/tsc/lib/*.d.ts'] }),
                pack: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'] }),
                codegen: run({ cache: true, outputs: ['{projectRoot}/generated'] }),
                emit: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                docs: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/docs'] }),
            }),
            projectFiles: ['src/index.ts'],
        };

        await expect(checked({ files: IGNORED, projects: { lib } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports a machine path in the configuration of a project a cached task hashes or in cached inputs, a path outside the workspace in a cached target, hashed variables naming this machine or a path outside the workspace, and a cached task hashing no file of its workspace executor', async () => {
        vi.stubEnv('RASM_CONFORMANCE_TOOL', `node ${homedir()}/bin/tool`);
        vi.stubEnv('RASM_CONFORMANCE_PREFIX', '/opt/rasm');
        const rows = [
            'lib | lib:codegen runs an executor of tool and hashes no file of tool',
            'lib | lib:codegen-env runs an executor of tool and hashes no file of tool',
            'lib | lib:build hashes ../shared/** outside the workspace',
            `lib | lib:build.inputs.2.runtime holds ${homedir()}/bin/tsc --version, which names a folder of this machine`,
            `lib | lib:build.options.cwd holds ${tmpdir()}, which names a folder of this machine`,
            `lib | lib:build.options.scratch holds ${realpathSync(tmpdir())}, which names a folder of this machine`,
            `lib | lib:build runs in ${tmpdir()} outside the workspace`,
            `lib | lib:build:release runs in ${tmpdir()} outside the workspace`,
            `lib | lib:serve.options.command holds node ${homedir()}/serve.js`,
            `tool | tool.namedInputs.scratch.0 holds ${tmpdir()}/**`,
            `tool | tool:serve.options.command holds node ${homedir()}/serve.js`,
            `lib | lib:build hashes RASM_CONFORMANCE_TOOL=node ${homedir()}/bin/tool, which names a folder of this machine`,
            'lib | lib:build hashes RASM_CONFORMANCE_PREFIX=/opt/rasm, which names a folder of this machine',
        ];
        const lib = {
            targets: cleaned({
                build: run({
                    cache: true,
                    inputs: ['{workspaceRoot}/../shared/**', { input: 'default', projects: ['tool'] }, { runtime: `${homedir()}/bin/tsc --version` }, { env: 'RASM_CONFORMANCE_TOOL' }, { env: 'RASM_CONFORMANCE_PREFIX' }],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                    options: { cwd: tmpdir(), scratch: realpathSync(tmpdir()) },
                    configurations: { release: {} },
                }),
                codegen: owned(['default']),
                'codegen-env': { ...owned(['default', { input: 'environment', projects: ['tool'] }]), outputs: [] },
                serve: run({ options: { command: `node ${homedir()}/serve.js` } }),
            }),
        };

        await expect(checked({ files: IGNORED, projects: { lib, tool: tool({ namedInputs: { scratch: [`${tmpdir()}/**`], environment: [{ env: 'RASM_CONFORMANCE_MODE' }] }, targets: { serve: run({ options: { command: `node ${homedir()}/serve.js` } }) } }) } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports a task depending on a task that forwards the parameters of the run to its tool targets, by name or across projects lacking the target, without flagging tasks of non-forwarding targets', async () => {
        const rows = ['lib | lib:build depends on peer:build,', 'lib | lib:check depends on app:codegen,', 'indirect | indirect:build depends on peer:build,'];

        await expect(
            checked(
                {
                    files: IGNORED,
                    projects: {
                        root: { root: '.', targets: { check: aggregate('check'), 'check--cpp': run() } },
                        app: { targets: { codegen: aggregate('codegen'), 'codegen--cf': run() } },
                        leaf: { targets: { check: run() } },
                        peer: { targets: { build: aggregate('build'), 'build--tsc': run() } },
                        bridge: { targets: { check: run() }, depsItCreates: ['peer'] },
                        shield: { targets: { build: run() }, depsItCreates: ['peer'] },
                        lib: { targets: { build: run({ dependsOn: ['^build'] }), check: run({ dependsOn: ['app:codegen', 'leaf:check'] }) }, depsItCreates: ['peer'] },
                        indirect: { targets: { build: run({ dependsOn: ['^build'] }) }, depsItCreates: ['bridge'] },
                        shielded: { targets: { build: run({ dependsOn: ['^build'] }) }, depsItCreates: ['shield'] },
                        consumer: { targets: { check: run({ dependsOn: ['^check'] }) }, depsItCreates: ['leaf'] },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports Windows drive and UNC paths, per-command cwd outside the workspace, and cached tasks hashing files inside their own outputs', async () => {
        const rows = [
            String.raw`lib | lib:build hashes D:\external\** outside the workspace`,
            String.raw`lib | lib:build hashes \\server\share\** outside the workspace`,
            'lib | lib:build runs in ../outside outside the workspace',
            String.raw`lib | lib:build runs in C:\temp outside the workspace`,
            'lib | lib:self hashes .artifacts/tsc/self/**/* inside its own output .artifacts/tsc/self',
        ];
        const lib = {
            targets: cleaned({
                build: {
                    executor: 'nx:run-commands',
                    cache: true,
                    inputs: ['{projectRoot}/src/**/*', String.raw`{workspaceRoot}/D:\external\**`, String.raw`{workspaceRoot}/\\server\share\**`],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                    options: {
                        commands: [
                            { command: 'echo ok', cwd: '{projectRoot}' },
                            { command: 'echo bad', cwd: '{workspaceRoot}/../outside' },
                            { command: 'echo drive', cwd: String.raw`C:\temp` },
                        ],
                    },
                },
                self: run({ cache: true, inputs: ['{projectRoot}/src/**/*', '{workspaceRoot}/.artifacts/tsc/self/**/*'], outputs: ['{workspaceRoot}/.artifacts/tsc/self'] }),
            }),
            projectFiles: ['src/index.ts'],
        };

        await expect(checked({ files: IGNORED, projects: { lib } }, rows)).resolves.toStrictEqual(rows);
    });
});
