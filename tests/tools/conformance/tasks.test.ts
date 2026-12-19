import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import type { TargetConfiguration } from '@nx/devkit';
import tasksRule from '@rasm/conformance/tasks/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { assert, describe, expect, vi } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': 'generated/\n', 'libs/lib/entry.ts': '' };
const STORE_TOOL = '/nix/store/aw88kfxqdfn0b5nm0phckrs3izp272w4-tool/bin/tool';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: TargetConfiguration = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });
const aggregate = (name: string): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }] });
const codegen = (...inputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({ executor: '@example/tool:run', cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tasks', () => {
    it('accepts ignored outputs, sibling prefixes, hashed executors, store paths, and machine paths on unhashed projects', async ({ workspace }) => {
        const environment = { TASK_MODE: 'ci', TASK_TOOL: STORE_TOOL };
        Object.entries(environment).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/tool/executor.ts': '' },
            projects: {
                lib: {
                    targets: {
                        build: run({
                            cache: true,
                            inputs: ['{projectRoot}/**/*', '{projectRoot}/../shared/**', ...Object.keys(environment).map((env) => ({ env }))],
                            outputs: ['{workspaceRoot}/.artifacts/tsc/{projectName}'],
                            options: { cwd: '{projectRoot}', scratch: `.cache${tmpdir()}` },
                            configurations: { release: { command: 'echo 2001-01-01T00:00:00Z' } },
                        }),
                        check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
                        pack: run({ cache: true, outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { preview: { out: 'dist/preview' } }, dependsOn: ['build'] }),
                        codegen: codegen('default', { input: 'default', projects: ['tool'] }),
                        serve: run({ inputs: [`${homedir()}/serve.js`] }),
                    },
                },
                installer: { targets: { install: run({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }) } },
                tool: { metadata: { js: { packageName: '@example/tool' } } },
            },
        });

        expect(violations).toStrictEqual([]);
    });

    it.for<readonly [TargetConfiguration, string, string]>([
        [{ outputs: ['!{workspaceRoot}/.artifacts/**'] }, 'lib:bundle', '.'],
        [{ outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }, 'lib:bundle:inplace', 'libs/lib/src'],
        [{ outputs: ['{projectRoot}/generated'] }, 'lib:bundle', 'libs/lib/generated'],
    ])('refuses cached output %o that git does not ignore as %s writing %s', async ([target, task, folder], { workspace }) => {
        await expect(runRule(workspace, tasksRule, undefined, { files: FILES, projects: { lib: { targets: { bundle: run({ cache: true, ...target }) } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: `${task} writes ${folder}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` },
        ]);
    });

    it('refuses an output folder .nxignore includes again after .gitignore', async ({ workspace }) => {
        await expect(runRule(workspace, tasksRule, undefined, { files: { ...FILES, '.nxignore': '!dist/\n' }, projects: { lib: { targets: { bundle: run({ cache: true, outputs: ['{projectRoot}/dist'] }) } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: 'lib:bundle writes libs/lib/dist, which .gitignore ignores but .nxignore re-includes, align .nxignore with .gitignore' },
        ]);
    });

    it('reports tasks writing the same, a nested, or a glob-matched folder once across configurations', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: FILES,
            projects: {
                lib: {
                    targets: {
                        check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/shared'] }),
                        lint: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/shared'] }),
                        build: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'], configurations: { release: {}, preview: {} } }),
                        pack: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'], configurations: { release: {} } }),
                        emit: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                        types: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib1/types'] }),
                    },
                },
            },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:check writes .artifacts/shared, which holds .artifacts/shared of lib:lint' },
            { sourceProject: 'lib', message: 'lib:build writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/packed of lib:pack' },
            { sourceProject: 'lib', message: 'lib:emit writes .artifacts/emit, which holds .artifacts/emit/lib1/types of lib:types' },
        ]);
    });

    it('refuses outputs, inputs, and working directories outside the workspace, Windows paths included', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: FILES,
            projects: {
                lib: {
                    targets: {
                        escaped: run({ cache: true, outputs: ['{workspaceRoot}/../../escaped'] }),
                        parent: run({ cache: true, outputs: ['{workspaceRoot}/../one'] }),
                        absolute: run({ cache: true, options: { outputPath: '/*/external' } }),
                        hashing: run({ cache: true, inputs: ['{workspaceRoot}/../shared/**', String.raw`{workspaceRoot}/D:\external\**`, String.raw`{workspaceRoot}/\\server\share\**`] }),
                        running: run({ cache: true, options: { cwd: '{workspaceRoot}/../outside' }, configurations: { windows: { cwd: String.raw`C:\temp` } } }),
                    },
                },
            },
        });

        assert.sameDeepMembers(
            violations,
            [
                'lib:escaped writes ../../escaped outside the workspace, write it under an ignored folder inside',
                'lib:parent writes ../one outside the workspace, write it under an ignored folder inside',
                'lib:absolute writes / outside the workspace, write it under an ignored folder inside',
                'lib:hashing hashes ../shared/** outside the workspace, move it inside',
                String.raw`lib:hashing hashes D:\external\** outside the workspace, move it inside`,
                String.raw`lib:hashing hashes \\server\share\** outside the workspace, move it inside`,
                'lib:running runs in ../outside outside the workspace, run it inside',
                String.raw`lib:running:windows runs in C:\temp outside the workspace, run it inside`,
            ].map((message) => ({ sourceProject: 'lib', message })),
        );
    });

    it('refuses inputs inside the output of the same task once, found on disk or by pattern', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/lib/dist/stale.js': '', 'libs/lib/.artifacts/packed/stale.js': '' },
            projects: {
                lib: {
                    targets: {
                        bundle: run({ cache: true, inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }], outputs: ['{projectRoot}/{options.out}'], options: { out: '.artifacts/base' }, configurations: { release: { out: 'dist' } } }),
                        pack: run({ cache: true, inputs: [{ fileset: '{projectRoot}/.artifacts/packed/stale.js', includeIgnored: true }], outputs: ['{projectRoot}/.artifacts/packed'] }),
                        types: run({ cache: true, inputs: ['{projectRoot}/**/*', '{workspaceRoot}/.artifacts/types/**/*'], outputs: ['{workspaceRoot}/.artifacts/types'] }),
                    },
                },
            },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:bundle:release hashes libs/lib/dist/stale.js inside its own output libs/lib/dist, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:pack hashes libs/lib/.artifacts/packed/stale.js inside its own output libs/lib/.artifacts/packed, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:types hashes .artifacts/types/**/* inside its own output .artifacts/types, exclude outputs from its inputs' },
        ]);
    });

    it('refuses cached cleaners and cached tasks depending on a cleaner', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/cached/entry.ts': '' },
            projects: { lib: { targets: { clean: { executor: '@rasm/nx:clean' }, bundle: run({ cache: true, dependsOn: ['clean'] }), serve: run({ dependsOn: ['clean'] }) } }, cached: { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } } },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:bundle is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
            { sourceProject: 'cached', message: 'cached:clean is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
        ]);
    });

    it('refuses dependencies on an aggregate forwarding parameters, reached directly or through a project without the target', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: FILES,
            projects: {
                app: { targets: { codegen: aggregate('codegen'), 'codegen--cf': run() } },
                leaf: { targets: { check: run() } },
                peer: { targets: { build: aggregate('build'), 'build--tsc': run() } },
                bridge: { targets: { check: run() }, implicitDependencies: ['peer'] },
                shield: { targets: { build: run() }, implicitDependencies: ['peer'] },
                lib: { targets: { build: run({ dependsOn: ['^build'] }), check: run({ dependsOn: ['app:codegen', 'leaf:check'] }) }, implicitDependencies: ['peer'] },
                indirect: { targets: { build: run({ dependsOn: ['^build'] }) }, implicitDependencies: ['bridge'] },
                shielded: { targets: { build: run({ dependsOn: ['^build'] }) }, implicitDependencies: ['shield'] },
            },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:build depends on peer:build, which forwards run parameters to its tool targets, depend on build--*' },
            { sourceProject: 'lib', message: 'lib:check depends on app:codegen, which forwards run parameters to its tool targets, depend on codegen--*' },
            { sourceProject: 'indirect', message: 'indirect:build depends on peer:build, which forwards run parameters to its tool targets, depend on build--*' },
        ]);
    });

    it('refuses a workspace executor whose project the task does not hash', async ({ workspace }) => {
        await expect(runRule(workspace, tasksRule, undefined, { files: { ...FILES, 'libs/tool/executor.ts': '' }, projects: { lib: { targets: { codegen: codegen('default') } }, tool: { metadata: { js: { packageName: '@example/tool' } } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: 'lib:codegen runs an executor of tool and hashes no file of tool, state the modules it loads in its inputs' },
        ]);
    });

    it('refuses machine folders in hashed configuration and in values of hashed environment variables', async ({ workspace }) => {
        const command = `node ${homedir()}/bin/tool`;
        vi.stubEnv('TASK_COMMAND', command);
        vi.stubEnv('TASK_PREFIX', '/opt/tools');
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/tool/executor.ts': '' },
            projects: {
                lib: { targets: { bundle: run({ cache: true, inputs: [{ input: 'default', projects: ['tool'] }, { runtime: `${tmpdir()}/tool --version` }, { env: 'TASK_COMMAND' }, { env: 'TASK_PREFIX' }], options: { home: homedir(), scratch: realpathSync(tmpdir()) } }) } },
                tool: { namedInputs: { scratch: [`${tmpdir()}/**`] } },
            },
        });

        assert.sameDeepMembers(violations, [
            ...[
                ['lib:bundle.options.home', homedir()],
                ['lib:bundle.options.scratch', realpathSync(tmpdir())],
                ['lib:bundle.inputs.1.runtime', `${tmpdir()}/tool --version`],
            ].map(([at, text]) => ({ sourceProject: 'lib', message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
            { sourceProject: 'tool', message: `tool.namedInputs.scratch.0 holds ${tmpdir()}/**, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` },
            ...[
                ['TASK_COMMAND', command],
                ['TASK_PREFIX', '/opt/tools'],
            ].map(([variable, held]) => ({ sourceProject: 'lib', message: `lib:bundle hashes ${variable}=${held}, which names a folder of this machine or a path outside the workspace, drop it from the inputs` })),
        ]);
    });

    it('refuses environment variables, set or not, and runtime commands whose value differs by machine', async ({ workspace }) => {
        vi.stubEnv('HOME', undefined);
        const variables = ['HOME', 'GITHUB_RUN_ID', 'ZELLIJ_SESSION_NAME', 'RUNNER_TEMP'];
        const commands = ['sw_vers -buildVersion', 'hostname', 'whoami', 'id -un', 'uname -n', '/opt/homebrew/bin/tool --version', '/Users/alice/tool --version'];
        const portable = [`${STORE_TOOL} --version`, 'uname -sm', 'node --version'];
        const violations = await runRule(workspace, tasksRule, undefined, { files: FILES, projects: { lib: { targets: { check: run({ cache: true, inputs: [...variables.map((env) => ({ env })), ...[...commands, ...portable].map((runtime) => ({ runtime }))] }) } } } });

        assert.sameDeepMembers(violations, [
            ...variables.map((variable) => ({ sourceProject: 'lib', message: `lib:check hashes ${variable}, which is a machine-local environment variable, drop it from the inputs` })),
            ...commands.map((command) => ({ sourceProject: 'lib', message: `lib:check hashes machine-specific runtime input "${command}", drop machine-local commands or paths` })),
        ]);
    });
});
