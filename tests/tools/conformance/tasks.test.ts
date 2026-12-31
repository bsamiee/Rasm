import { mkdirSync, realpathSync, symlinkSync } from 'node:fs';
import { homedir, hostname, tmpdir, userInfo } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { TargetConfiguration } from '@nx/devkit';
import tasksRule from '@rasm/conformance/tasks/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { assert, describe, expect, vi } from 'vitest';
import { runRule } from '#/run-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const externalNodes = { 'npm:@example/plugin': { type: 'npm', name: 'npm:@example/plugin', data: { version: '1.0.0', packageName: '@example/plugin' } } } as const;
const FILES = { '.gitignore': '.artifacts/\ndist/\n', 'libs/lib/entry.ts': '' };

const codegen = (inputs: NonNullable<TargetConfiguration['inputs']>, target: TargetConfiguration = {}): TargetConfiguration => ({ executor: '@example/tool:run', cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'], ...target });
const commandTarget = (target: TargetConfiguration = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const installTool = (workspace: Workspace) =>
    workspace
        .write({
            'node_modules/@example/plugin/package.json': Formatter.formatJson({ name: '@example/plugin', version: '1.0.0', main: 'index.js' }),
            'node_modules/@example/plugin/index.js': '',
            'libs/tool/package.json': Formatter.formatJson({ name: '@example/tool', version: '1.0.0', executors: './executors.json' }),
            'libs/tool/executors.json': Formatter.formatJson({ executors: { run: { implementation: './run/executor.ts', schema: './run/schema.json' }, lint: { implementation: './lint/executor.ts', schema: './lint/schema.json' } } }),
            'libs/tool/run/schema.json': '{}',
            'libs/tool/run/executor.ts': "import '../helper.ts';\n",
            'libs/tool/lint/schema.json': '{}',
            'libs/tool/lint/executor.ts': "import '../helper.ts';\nexport const load = () => import('@example/plugin');\n",
            'libs/tool/helper.ts': '',
        })
        .install(pathToFileURL(join(workspace.root, 'libs/tool/package.json')).href);

// --- [TESTS] ---------------------------------------------------------------------------

describe('tasks', () => {
    it('accepts ignored outputs, sibling prefixes, hashed executors, store paths, and machine paths on unhashed projects', async ({ workspace }) => {
        const environment = { TASK_MODE: 'ci', TASK_TOOL: '/nix/store/tool/bin/tool' };
        Object.entries(environment).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        const violations = await runRule(installTool(workspace), tasksRule, undefined, {
            files: FILES,
            projects: {
                lib: {
                    targets: {
                        build: commandTarget({
                            cache: true,
                            inputs: ['{projectRoot}/**/*', '{projectRoot}/../shared/**', ...Object.keys(environment).map((env) => ({ env }))],
                            outputs: ['{workspaceRoot}/.artifacts/tsc/{projectName}'],
                            options: { cwd: '{projectRoot}', scratch: `.cache${tmpdir()}` },
                            configurations: { release: { command: 'echo 2001-01-01T00:00:00Z' } },
                        }),
                        check: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
                        pack: commandTarget({ cache: true, outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { preview: { out: 'dist/preview' } }, dependsOn: ['build'] }),
                        codegen: codegen(['default', { input: 'default', projects: ['tool'] }]),
                        serve: commandTarget({ inputs: [`${homedir()}/serve.js`] }),
                    },
                },
                installer: { targets: { install: commandTarget({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }) } },
                tool: {},
            },
        });

        expect(violations).toStrictEqual([]);
    });

    it.for<readonly [TargetConfiguration, string, string]>([
        [{ outputs: ['!{workspaceRoot}/.artifacts/**'] }, 'lib:bundle', '.'],
        [{ outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }, 'lib:bundle:inplace', 'libs/lib/src'],
        [{ outputs: ['{projectRoot}/generated'] }, 'lib:bundle', 'libs/lib/generated'],
    ])('refuses cached output %o that git does not ignore as %s writing %s', async ([target, task, folder], { workspace }) => {
        await expect(runRule(workspace, tasksRule, undefined, { files: FILES, projects: { lib: { targets: { bundle: commandTarget({ cache: true, ...target }) } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: `${task} writes ${folder}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` },
        ]);
    });

    it('reports tasks writing the same, a nested, or a glob-matched folder once across configurations', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: FILES,
            projects: {
                lib: {
                    targets: {
                        check: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/shared'] }),
                        lint: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/shared'] }),
                        build: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'], configurations: { release: {}, preview: {} } }),
                        pack: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'], configurations: { release: {} } }),
                        emit: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                        types: commandTarget({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib1/types'] }),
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
                        escaped: commandTarget({ cache: true, outputs: ['{workspaceRoot}/../../escaped'] }),
                        parent: commandTarget({ cache: true, outputs: ['{workspaceRoot}/../one'] }),
                        absolute: commandTarget({ cache: true, options: { outputPath: '/*/external' } }),
                        hashing: commandTarget({ cache: true, inputs: ['{workspaceRoot}/../shared/**', String.raw`{workspaceRoot}/D:\external\**`, String.raw`{workspaceRoot}/\\server\share\**`] }),
                        running: commandTarget({ cache: true, options: { cwd: '{workspaceRoot}/../outside' }, configurations: { windows: { cwd: String.raw`C:\temp` } } }),
                    },
                },
            },
        });

        assert.sameDeepMembers(
            violations,
            [
                'lib:escaped writes ../escaped outside the workspace, write it under an ignored folder inside',
                'lib:parent writes one, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder',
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
                        bundle: commandTarget({ cache: true, inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }], dependsOn: ['pack'], outputs: ['{projectRoot}/{options.out}'], options: { out: '.artifacts/base' }, configurations: { release: { out: 'dist' } } }),
                        pack: commandTarget({ cache: true, inputs: [{ fileset: '{projectRoot}/.artifacts/packed/stale.js', includeIgnored: true }], outputs: ['{projectRoot}/.artifacts/packed'] }),
                        types: commandTarget({ cache: true, inputs: ['{projectRoot}/**/*', '{workspaceRoot}/.artifacts/types/**/*'], outputs: ['{workspaceRoot}/.artifacts/types'] }),
                    },
                },
            },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:bundle hashes libs/lib/**/* inside its own output libs/lib/.artifacts/base, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:bundle:release hashes libs/lib/dist/stale.js inside its own output libs/lib/dist, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:pack hashes libs/lib/.artifacts/packed/stale.js inside its own output libs/lib/.artifacts/packed, exclude outputs from its inputs' },
            { sourceProject: 'lib', message: 'lib:types hashes .artifacts/types/**/* inside its own output .artifacts/types, exclude outputs from its inputs' },
        ]);
    });

    it('refuses cached cleaners and cached tasks depending on a cleaner', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/cached/entry.ts': '' },
            projects: { lib: { targets: { clean: { executor: '@rasm/nx:clean' }, bundle: commandTarget({ cache: true, dependsOn: ['clean'] }), serve: commandTarget({ dependsOn: ['clean'] }) } }, cached: { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } } },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:bundle is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
            { sourceProject: 'cached', message: 'cached:clean is cached and runs or depends on a @rasm/nx:clean task, drop the cache or that dependsOn entry' },
        ]);
    });

    it.for<readonly [string, TargetConfiguration, string, string]>([
        ['its modules', codegen(['default']), 'lib:codegen runs @example/tool:run', 'libs/tool/helper.ts, libs/tool/run/executor.ts, libs/tool/run/schema.json'],
        ['a module beside a hashed one', codegen(['{workspaceRoot}/libs/tool/run/**/*']), 'lib:codegen runs @example/tool:run', 'libs/tool/helper.ts'],
        ['a package a step loads on demand', codegen([{ input: 'default', projects: ['tool'] }, { externalDependencies: [] }], { options: { commands: [{ executor: '@example/tool:lint' }] } }), 'lib:codegen runs @example/tool:lint', '@example/plugin'],
        ['a package one configuration loads', codegen([{ input: 'default', projects: ['tool'] }, { externalDependencies: [] }], { configurations: { release: { commands: [{ executor: '@example/tool:lint' }] } } }), 'lib:codegen:release runs @example/tool:lint', '@example/plugin'],
    ])('refuses an executor when the task does not hash %s', async ([, target, runs, missing], { workspace }) => {
        await expect(runRule(installTool(workspace), tasksRule, undefined, { files: FILES, projects: { lib: { targets: { codegen: target } }, tool: {} }, externalNodes })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: `${runs} and hashes no ${missing}, state every module and package it loads in its inputs` },
        ]);
    });

    it('accepts a step whose modules and package every configuration hashes', async ({ workspace }) => {
        const target = codegen([{ input: 'default', projects: ['tool'] }, { externalDependencies: ['@example/plugin'] }, { runtime: 'node --version' }], { options: { commands: ['true', { executor: '@example/tool:lint' }] }, configurations: { release: {} } });

        await expect(runRule(installTool(workspace), tasksRule, undefined, { files: FILES, projects: { lib: { targets: { codegen: target } }, tool: {} }, externalNodes })).resolves.toStrictEqual([]);
    });

    it.for<readonly [string, readonly string[], readonly string[]]>([
        ['one path of a folder nothing wrote yet', ['{workspaceRoot}/.artifacts/out/*/types'], ['{workspaceRoot}/.artifacts/out/lib/*']],
        ['a descendant', ['{workspaceRoot}/.artifacts/out/**/*.d.ts'], ['{workspaceRoot}/.artifacts/out/lib']],
        ['a folder a link leads to', ['{workspaceRoot}/.artifacts/linked/lib'], ['{workspaceRoot}/.artifacts/out/lib']],
        ['the names an exclusion of one leaves in', ['{workspaceRoot}/.artifacts/out/[a-z]*.js', '!{workspaceRoot}/.artifacts/out/a*'], ['{workspaceRoot}/.artifacts/out/[a-z]*.js']],
    ])('refuses outputs sharing %s', async ([, first, second], { workspace }) => {
        mkdirSync(join(workspace.root, '.artifacts/out'), { recursive: true });
        symlinkSync('out', join(workspace.root, '.artifacts/linked'));
        const violations = await runRule(workspace, tasksRule, undefined, { files: FILES, projects: { lib: { targets: { emit: commandTarget({ cache: true, outputs: [...first] }), types: commandTarget({ cache: true, outputs: [...second] }) } } } });

        expect(violations.map(({ message }) => /^lib:(?:emit|types) writes \.artifacts\/out\S*, which holds \.artifacts\/out\S* of lib:(?:emit|types)$/v.test(message))).toStrictEqual([true]);
    });

    it.for<readonly [string, readonly string[], readonly string[]]>([
        ['file types', ['{workspaceRoot}/.artifacts/out/*.js'], ['{workspaceRoot}/.artifacts/out/*.map']],
        ['a child its sibling excludes', ['{workspaceRoot}/.artifacts/out', '!{workspaceRoot}/.artifacts/out/lib/**'], ['{workspaceRoot}/.artifacts/out/lib']],
        ['escaped names', [String.raw`{workspaceRoot}/.artifacts/out/\[id\]`], ['{workspaceRoot}/.artifacts/out/i']],
        ['depths', ['{workspaceRoot}/.artifacts/out/*/types'], ['{workspaceRoot}/.artifacts/out/lib/deep/*']],
    ])('accepts outputs dividing one folder by %s', async ([, first, second], { workspace }) => {
        await expect(runRule(workspace, tasksRule, undefined, { files: FILES, projects: { lib: { targets: { emit: commandTarget({ cache: true, outputs: [...first] }), types: commandTarget({ cache: true, outputs: [...second] }) } } } })).resolves.toStrictEqual([]);
    });

    it('refuses an exclusion that drops a stated file and accepts one scoped to another folder', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/lib/README.md': '', 'libs/tool/README.md': '' },
            projects: {
                lib: { targets: { pack: commandTarget({ cache: true, inputs: ['{projectRoot}/README.md', '{projectRoot}/**/*', '!{projectRoot}/**/*.md'] }), check: commandTarget({ cache: true, inputs: ['{projectRoot}/README.md', '{workspaceRoot}/libs/tool/**/*', '!{workspaceRoot}/libs/tool/**/*.md'] }) } },
                tool: {},
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'lib', message: 'lib:pack states libs/lib/README.md and an exclusion among its inputs drops it, scope that exclusion to the files it belongs to' }]);
    });

    it('accepts a pattern reaching its own output once an exclusion leaves that folder out', async ({ workspace }) => {
        await expect(
            runRule(workspace, tasksRule, undefined, {
                files: { ...FILES, '.artifacts/types/lib/stale.d.ts': '' },
                projects: { lib: { targets: { types: commandTarget({ cache: true, inputs: ['{workspaceRoot}/.artifacts/types/**/*', '!{workspaceRoot}/.artifacts/types/lib/**'], outputs: ['{workspaceRoot}/.artifacts/types/lib'] }) } } },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('refuses a generated file a dependency imports only for a task stating it loads that dependency', async ({ workspace }) => {
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/lib/entry.ts': "import '../tool/api.ts';\n", 'libs/tool/api.ts': "import './dist/schema.js';\n", 'libs/tool/dist/schema.js': '' },
            imports: { 'libs/lib/entry.ts': ['tool'] },
            projects: {
                lib: { targets: { load: commandTarget({ cache: true, inputs: ['default', '^default'] }), archive: commandTarget({ cache: true, inputs: ['default'] }), scan: commandTarget({ cache: true, inputs: ['{workspaceRoot}/libs/**/*.ts'] }) } },
                tool: { targets: { emit: commandTarget({ outputs: ['{projectRoot}/dist'] }) } },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'lib', message: 'lib:load reads libs/tool/dist/schema.js through libs/lib/entry.ts, which tool:emit writes and no dependency of lib:load runs, depend on tool:emit' }]);
    });

    it('refuses an ignored file another task writes unless that task runs first', async ({ workspace }) => {
        const inputs = [{ fileset: '{workspaceRoot}/.artifacts/api/**/*', includeIgnored: true }];
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'libs/lib/entry.ts': "import './dist/client.js';\n", 'libs/lib/dist/client.js': '' },
            projects: {
                lib: {
                    targets: {
                        codegen: commandTarget({ outputs: ['{projectRoot}/dist'] }),
                        bundle: commandTarget({ cache: true, inputs, dependsOn: ['tool:emit'] }),
                        check: commandTarget({ cache: true, inputs: ['default'], dependsOn: ['codegen'] }),
                        lint: commandTarget({ cache: true, inputs: ['{workspaceRoot}/libs/tool/**/*', { fileset: '{workspaceRoot}/.artifacts/notes.md', includeIgnored: true }] }),
                        pack: commandTarget({ cache: true, inputs }),
                        test: commandTarget({ cache: true, inputs: ['default'] }),
                    },
                },
                tool: { targets: { emit: commandTarget({ outputs: ['{workspaceRoot}/.artifacts/api'] }) } },
            },
        });

        assert.sameDeepMembers(violations, [
            { sourceProject: 'lib', message: 'lib:pack reads .artifacts/api/**/*, which tool:emit writes and no dependency of lib:pack runs, depend on tool:emit' },
            { sourceProject: 'lib', message: 'lib:test reads libs/lib/dist/client.js through libs/lib/entry.ts, which lib:codegen writes and no dependency of lib:test runs, depend on lib:codegen' },
        ]);
    });

    it('refuses hashed configuration and environment values naming a folder, the host or the user of this machine', async ({ workspace }) => {
        const variables = { TASK_COMMAND: `node ${homedir()}/bin/tool`, TASK_HOST: hostname(), TASK_USER: userInfo().username };
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        vi.stubEnv('TASK_UNSET', undefined);
        const violations = await runRule(workspace, tasksRule, undefined, {
            files: { ...FILES, 'nx.json': { namedInputs: { compiler: [{ runtime: `${homedir()}/bin/cc --version` }] } }, 'libs/tool/executor.ts': '' },
            projects: {
                lib: { targets: { bundle: commandTarget({ cache: true, inputs: [{ input: 'default', projects: ['tool'] }, { runtime: `${tmpdir()}/tool --version` }, ...[...Object.keys(variables), 'TASK_UNSET'].map((env) => ({ env }))], options: { home: homedir(), scratch: realpathSync(tmpdir()) } }) } },
                tool: { namedInputs: { scratch: [`${tmpdir()}/**`] } },
            },
        });

        const folders = [
            [{ file: 'nx.json' }, 'nx.json.namedInputs.compiler.0.runtime', `${homedir()}/bin/cc --version`],
            [{ sourceProject: 'lib' }, 'lib:bundle.options.home', homedir()],
            [{ sourceProject: 'lib' }, 'lib:bundle.options.scratch', realpathSync(tmpdir())],
            [{ sourceProject: 'lib' }, 'lib:bundle.inputs.1.runtime', `${tmpdir()}/tool --version`],
            [{ sourceProject: 'tool' }, 'tool.namedInputs.scratch.0', `${tmpdir()}/**`],
        ] as const;

        assert.sameDeepMembers(violations, [
            ...folders.map(([owner, path, text]) => ({ ...owner, message: `${path} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
            ...Object.entries(variables).map(([variable, value]) => ({ sourceProject: 'lib', message: `lib:bundle hashes ${variable}=${value}, which names this machine or one of its folders, drop it from the inputs` })),
        ]);
    });
});
