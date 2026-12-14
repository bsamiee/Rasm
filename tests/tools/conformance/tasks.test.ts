import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { resolveRule } from '@nx/conformance/resolve-rule';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import type { Record } from 'effect';
import { assert, describe, expect, it, vi } from 'vitest';
import { reported } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IGNORED = { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': 'generated/\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = ({ options = {}, ...target }: Omit<TargetConfiguration<Record.ReadonlyRecord<string, string>>, 'executor'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', ...target, options: { command: 'true', ...options } });

const cleaned = (targets: Record.ReadonlyRecord<string, TargetConfiguration>) => ({ clean: { executor: '@rasm/nx:clean' }, ...targets });

const tool = (data: Omit<ProjectConfiguration, 'root'> = {}) => ({ metadata: { js: { packageName: '@rasm/tool' } }, projectFiles: ['executor.ts'], ...data });

const aggregate = (name: string): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }] });

const owned = (inputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({ ...run({ cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] }), executor: '@rasm/tool:run' });

const loaded = await resolveRule({ rule: './tools/conformance/tasks/rule.ts' });
assert(loaded.data !== null, String(loaded.error));
const checked = reported(loaded.data.ruleModule, undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tasks', () => {
    it('treats an exclusion-only output list as a workspace-wide write', async () => {
        await expect(
            checked({
                files: IGNORED,
                projects: { lib: { targets: { bundle: run({ cache: true, outputs: ['!{workspaceRoot}/.artifacts/**'] }) } } },
            }),
        ).resolves.toStrictEqual([{ sourceProject: 'lib', message: 'lib:bundle writes ., which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder' }]);
    });

    it('rejects files hashed from a cached output selected only in a nondefault configuration', async () => {
        const violations = await checked({
            files: { ...IGNORED, 'libs/lib/dist/stale.js': '' },
            projects: {
                lib: {
                    targets: {
                        bundle: run({
                            cache: true,
                            inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }],
                            outputs: ['{projectRoot}/{options.out}'],
                            options: { out: '.artifacts/base' },
                            configurations: { release: { out: 'dist' } },
                        }),
                    },
                    projectFiles: ['entry.ts'],
                },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'lib', message: 'lib:bundle:release hashes libs/lib/dist/stale.js inside its own output libs/lib/dist, exclude outputs from its inputs' }]);
    });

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

        await expect(checked({ files: IGNORED, projects: { lib, host: { targets: { install: run({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }), clean: run() } }, tool: tool() } })).resolves.toStrictEqual([]);
    });

    it('accepts cached outputs in sibling folders sharing a name prefix and a path leaving its project for another workspace folder', async () => {
        const lib = {
            targets: cleaned({
                build: run({ cache: true, inputs: ['{projectRoot}/../shared/**'], outputs: ['{workspaceRoot}/.artifacts/tsc/lib'], options: { command: 'node ../../tools/build.js' } }),
                check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
            }),
        };

        await expect(checked({ files: IGNORED, projects: { lib } })).resolves.toStrictEqual([]);
    });

    it('reports one collision for targets writing the same folder and checks every output under a workspace-wide write', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:build writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib of lib:check' },
            { sourceProject: 'root', message: 'root:build writes ., which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder' },
            { sourceProject: 'root', message: 'root:build writes ., which holds .artifacts/tsc/lib of lib:build' },
            { sourceProject: 'root', message: 'root:build writes ., which holds .artifacts/tsc/lib of lib:check' },
            { sourceProject: 'lib', message: 'lib:check writes ../escaped outside the workspace, write it under an ignored folder inside' },
        ];
        const lib = { targets: cleaned({ build: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }), check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/', '{workspaceRoot}/../../escaped'] }) }) };

        const violations = await checked({ files: IGNORED, projects: { lib, root: { root: '.', targets: cleaned({ build: run({ cache: true, outputs: ['{projectRoot}'] }) }) } } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports a cached clean task and a cached task depending on clean', async () => {
        const expected = [
            { sourceProject: 'cache', message: 'cache:clean is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
            { sourceProject: 'lib', message: 'lib:build is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
        ];

        const violations = await checked({ files: IGNORED, projects: { lib: { targets: cleaned({ build: run({ cache: true, outputs: [], dependsOn: ['clean'] }) }) }, cache: { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } } } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports unsafe output folders and distinguishes a real glob overlap from a common prefix', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:build:inplace writes libs/lib/src, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder' },
            { sourceProject: 'lib', message: 'lib:codegen writes libs/lib/generated, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder' },
            { sourceProject: 'lib', message: 'lib:build writes ../escaped outside the workspace, write it under an ignored folder inside' },
            { sourceProject: 'lib', message: 'lib:build:inplace writes ../escaped outside the workspace, write it under an ignored folder inside' },
            { sourceProject: 'lib', message: 'lib:check writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/packed of lib:pack' },
            { sourceProject: 'lib', message: 'lib:emit writes .artifacts/emit, which holds .artifacts/emit/lib1/types of lib:types' },
            { sourceProject: 'lib', message: 'lib:absolute writes / outside the workspace, write it under an ignored folder inside' },
        ];
        const lib = {
            targets: cleaned({
                build: run({ cache: true, outputs: ['{projectRoot}/{options.out}', '{workspaceRoot}/../../escaped'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }),
                check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib', '{workspaceRoot}/.artifacts/tsc/lib/*.d.ts'] }),
                pack: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'] }),
                codegen: run({ cache: true, outputs: ['{projectRoot}/generated'] }),
                emit: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                docs: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/docs'] }),
                types: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib1/types'] }),
                absolute: run({ cache: true, options: { outputPath: '/*/external' } }),
            }),
            projectFiles: ['src/index.ts'],
        };

        const violations = await checked({ files: IGNORED, projects: { lib } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports a machine path in the configuration of a project a cached task hashes or in cached inputs, a path outside the workspace in a cached target, hashed variables naming this machine or a path outside the workspace, and a cached task hashing no file of its workspace executor', async () => {
        vi.stubEnv('RASM_CONFORMANCE_TOOL', `node ${homedir()}/bin/tool`);
        vi.stubEnv('RASM_CONFORMANCE_PREFIX', '/opt/rasm');
        const expected = [
            { sourceProject: 'lib', message: 'lib:codegen runs an executor of tool and hashes no file of tool, state the modules it loads in its inputs' },
            { sourceProject: 'lib', message: 'lib:codegen-env runs an executor of tool and hashes no file of tool, state the modules it loads in its inputs' },
            { sourceProject: 'lib', message: 'lib:build hashes ../shared/** outside the workspace, move it inside' },
            { sourceProject: 'lib', message: `lib:build.inputs.2.runtime holds ${homedir()}/bin/tsc --version, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'lib', message: `lib:build.options.cwd holds ${tmpdir()}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'lib', message: `lib:build.options.scratch holds ${realpathSync(tmpdir())}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'lib', message: `lib:build runs in ${tmpdir()} outside the workspace, run it inside` },
            { sourceProject: 'lib', message: `lib:build:release runs in ${tmpdir()} outside the workspace, run it inside` },
            { sourceProject: 'lib', message: `lib:serve.options.command holds node ${homedir()}/serve.js, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'tool', message: `tool.namedInputs.scratch.0 holds ${tmpdir()}/**, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'tool', message: `tool:serve.options.command holds node ${homedir()}/serve.js, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            { sourceProject: 'lib', message: `lib:build hashes RASM_CONFORMANCE_TOOL=node ${homedir()}/bin/tool, which names a folder of this machine or a path outside the workspace, drop it from the inputs` },
            { sourceProject: 'lib', message: 'lib:build hashes RASM_CONFORMANCE_PREFIX=/opt/rasm, which names a folder of this machine or a path outside the workspace, drop it from the inputs' },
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

        const violations = await checked({ files: IGNORED, projects: { lib, tool: tool({ namedInputs: { scratch: [`${tmpdir()}/**`], environment: [{ env: 'RASM_CONFORMANCE_MODE' }] }, targets: { serve: run({ options: { command: `node ${homedir()}/serve.js` } }) } }) } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports a task depending on a task that forwards the parameters of the run to its tool targets, by name or across projects lacking the target, without flagging tasks of non-forwarding targets', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:build depends on peer:build, which forwards run parameters to its tool targets, depend on build--*' },
            { sourceProject: 'lib', message: 'lib:check depends on app:codegen, which forwards run parameters to its tool targets, depend on codegen--*' },
            { sourceProject: 'indirect', message: 'indirect:build depends on peer:build, which forwards run parameters to its tool targets, depend on build--*' },
        ];

        const violations = await checked({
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
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports Windows drive and UNC paths, working directories outside the workspace, and cached tasks hashing their own outputs', async () => {
        const expected = [
            { sourceProject: 'lib', message: String.raw`lib:build hashes D:\external\** outside the workspace, move it inside` },
            { sourceProject: 'lib', message: String.raw`lib:build hashes \\server\share\** outside the workspace, move it inside` },
            { sourceProject: 'lib', message: 'lib:build runs in ../outside outside the workspace, run it inside' },
            { sourceProject: 'lib', message: String.raw`lib:build:windows runs in C:\temp outside the workspace, run it inside` },
            { sourceProject: 'lib', message: 'lib:self hashes .artifacts/tsc/self/**/* inside its own output .artifacts/tsc/self, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:ignored-self hashes libs/lib/dist/stale.js inside its own output libs/lib/dist, exclude outputs from its inputs' },
        ];
        const lib = {
            targets: cleaned({
                build: {
                    executor: 'nx:run-commands',
                    cache: true,
                    inputs: ['{projectRoot}/src/**/*', String.raw`{workspaceRoot}/D:\external\**`, String.raw`{workspaceRoot}/\\server\share\**`],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                    options: { command: 'echo test', cwd: '{workspaceRoot}/../outside' },
                    configurations: { windows: { cwd: String.raw`C:\temp` } },
                },
                self: run({ cache: true, inputs: ['{projectRoot}/src/**/*', '{workspaceRoot}/.artifacts/tsc/self/**/*'], outputs: ['{workspaceRoot}/.artifacts/tsc/self'] }),
                'ignored-self': run({ cache: true, inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }], outputs: ['{projectRoot}/dist'] }),
            }),
            projectFiles: ['src/index.ts'],
        };

        const violations = await checked({ files: { ...IGNORED, 'libs/lib/dist/stale.js': '' }, projects: { lib } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('rejects inherently machine-local env vars even when unset and deduplicates multi-configuration output overlaps per owning task pair', async () => {
        vi.stubEnv('HOME', undefined);
        vi.stubEnv('TMPDIR', undefined);
        const expected = [
            { sourceProject: 'lib', message: 'lib:build hashes HOME, which is a machine-local environment variable, drop it from the inputs' },
            { sourceProject: 'lib', message: 'lib:build hashes TMPDIR, which is a machine-local environment variable, drop it from the inputs' },
            { sourceProject: 'lib', message: 'lib:build writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/sub of lib:pack' },
        ];
        const lib = {
            targets: cleaned({
                build: run({
                    cache: true,
                    inputs: [{ env: 'HOME' }, { env: 'TMPDIR' }],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                    configurations: { release: { command: 'true' }, preview: { command: 'true' } },
                }),
                pack: run({
                    cache: true,
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib/sub'],
                    configurations: { release: { command: 'true' } },
                }),
            }),
        };

        const violations = await checked({ files: IGNORED, projects: { lib } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('rejects cached tasks hashing machine-specific sw_vers or /nix/store/ runtime inputs', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:check hashes machine-specific runtime input "sw_vers -buildVersion", drop sw_vers or /nix/store/ references' },
            { sourceProject: 'lib', message: 'lib:check hashes machine-specific runtime input "/nix/store/xyz-tool/bin/tool --version", drop sw_vers or /nix/store/ references' },
        ];

        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: {
                    targets: {
                        check: run({ cache: true, inputs: [{ runtime: 'sw_vers -buildVersion' }, { runtime: '/nix/store/xyz-tool/bin/tool --version' }, { runtime: 'node --version' }] }),
                    },
                },
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });
});
