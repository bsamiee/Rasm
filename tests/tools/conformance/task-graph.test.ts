import { execFileSync } from 'node:child_process';
import { homedir, tmpdir } from 'node:os';
import { resolveRule } from '@nx/conformance/resolve-rule';
import { conformanceRulesRunner } from '@nx/conformance/rules-runner';
import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/task-graph';
import { assert, describe, expect, it, onTestFinished, vi } from 'vitest';
import { project, reported, violations, withWorkspace } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = ({ options = {}, ...target }: Omit<TargetConfiguration<Readonly<Record<string, string>>>, 'executor'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', ...target, options: { command: 'true', ...options } });

const cleaned = (name: string, targets: Readonly<Record<string, TargetConfiguration>>, files: readonly string[] = []) =>
    project(name, { targets: { clean: { executor: 'nx:noop', dependsOn: [{ target: 'clean--*', params: 'forward' }] }, 'clean--tool': { executor: '@rasm/nx:clean', options: { targets: Object.keys(targets) } }, ...targets } }, files);

const tool = (data: Omit<ProjectConfiguration, 'root'> = {}) => project('tool', { metadata: { js: { packageName: '@rasm/tool' } }, ...data }, ['executor.ts']);

const owned = (inputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({ ...run({ cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] }), executor: '@rasm/tool:run' });

const checked = (...projects: readonly ProjectNodesWithFiles[]) => violations(rule, { requireCleanCoverage: true }, { projects, files: { '.gitignore': '.artifacts/\ndist/\n' } });

const stubbed = (variable: string, value: string) => {
    vi.stubEnv(variable, value);
    onTestFinished(() => {
        vi.unstubAllEnvs();
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task graph', () => {
    it('reports only actual task edges into wildcard argument forwarding', async () => {
        const rows = ['lib | lib build depends on build,', 'lib | lib build--tsc depends on codegen,'];
        const lib = project('lib', { targets: { build: run({ dependsOn: ['^build'] }), 'build--tsc': run({ dependsOn: ['app:codegen'] }) } }, ['index.ts'], ['peer']);
        const peer = project('peer', { targets: { build: { executor: 'nx:noop', dependsOn: [{ target: 'build--*', params: 'forward' }] }, 'build--tsc': run() } });
        const app = project('app', { targets: { codegen: { executor: 'nx:noop', dependsOn: [{ target: 'codegen--*', params: 'forward' }] }, 'codegen--tsc': run() } });
        const unrelated = project('unrelated', { targets: { build: run(), check: run({ dependsOn: ['build', '^build'] }) } });
        expect(reported(await checked(lib, peer, app, unrelated), rows)).toStrictEqual(rows);
    });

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

    it('allows disjoint output globs in a shared Git-ignored directory', async () => {
        const lib = cleaned(
            'lib',
            {
                'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist/*.js'] }),
                'build--css': run({ cache: true, outputs: ['{projectRoot}/dist/*.css'] }),
            },
            ['dist/client.js', 'dist/styles.css'],
        );
        await expect(checked(lib)).resolves.toStrictEqual([]);
    });

    it('reports a literal output captured by another output glob before either file exists', async () => {
        const rows = ['lib | lib:build--js writes libs/lib/dist/*.js, which holds libs/lib/dist/b.js of lib:build--b'];
        const lib = cleaned('lib', {
            'build--js': run({ cache: true, outputs: ['{projectRoot}/dist/*.js'] }),
            'build--b': run({ cache: true, outputs: ['{projectRoot}/dist/b.js'] }),
        });
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('reports a file that two different output globs actually capture', async () => {
        const rows = ['lib | lib:build--js writes libs/lib/dist/*.js, which holds libs/lib/dist/client.* of lib:build--client', 'lib | lib:build--client writes libs/lib/dist/client.*, which holds libs/lib/dist/*.js of lib:build--js'];
        const lib = cleaned(
            'lib',
            {
                'build--js': run({ cache: true, outputs: ['{projectRoot}/dist/*.js'] }),
                'build--client': run({ cache: true, outputs: ['{projectRoot}/dist/client.*'] }),
            },
            ['dist/client.js'],
        );
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('allows a generated glob explicitly covered by a Git ignore entry', async () => {
        const lib = project('lib', { targets: { 'build--data': run({ cache: true, outputs: ['{projectRoot}/dist/generated-*.json'] }) } }, ['dist/generated-app.json']);
        await expect(violations(rule, undefined, { projects: [lib], files: { 'libs/lib/.gitignore': '/dist/*.json\n' } })).resolves.toStrictEqual([]);
    });

    it('reports a materialized output that Git re-includes after an equivalent ignore glob', async () => {
        const lib = project('lib', { targets: { 'build--data': run({ cache: true, outputs: ['{projectRoot}/dist/generated-*.json'] }) } }, ['dist/generated-kept.json', 'dist/generated-other.json']);
        const rows = ['lib | lib:build--data writes libs/lib/dist/generated-kept.json, which git does not ignore'];
        expect(reported(await violations(rule, undefined, { projects: [lib], files: { 'libs/lib/.gitignore': '/dist/generated-*.json\n!/dist/generated-kept.json\n' } }), rows)).toStrictEqual(rows);
    });

    it('reports tracked files captured by an ignored output directory or glob but not files its outputs exclude', async () => {
        const tracked = ['dist/literal/tracked.ts', 'dist/pattern/tracked file.js', 'dist/pattern/kept.js'];
        const indexed = tracked.map((path) => `libs/lib/${path}`);
        const lib = project(
            'lib',
            {
                targets: {
                    'build--literal': run({ cache: true, outputs: ['{projectRoot}/dist/literal'] }),
                    'build--pattern': run({ cache: true, outputs: ['{projectRoot}/dist/pattern/*.js', '!{projectRoot}/dist/pattern/kept.js'] }),
                },
            },
            [...tracked, 'dist/pattern/generated.js'],
        );
        const found = await withWorkspace({ projects: [lib], files: { '.gitignore': 'dist/\n' } }, async (workspace) => {
            const options = { cwd: workspace.tree.root, stdio: 'pipe' as const };
            execFileSync('git', ['init', '--quiet'], options);
            execFileSync('git', ['add', '--force', '--', ...indexed], options);
            const { details } = await rule.implementation({ ...workspace, ruleOptions: undefined });
            return details.violations;
        });
        const rows = ['lib | lib:build--literal writes libs/lib/dist/literal/tracked.ts, which Git tracks', 'lib | lib:build--pattern writes libs/lib/dist/pattern/tracked file.js, which Git tracks'];
        expect(reported(found, rows)).toStrictEqual(rows);
    });

    it('reports outputs resolved from forwarded options and negation-only declarations', async () => {
        const rows = ['lib | lib:build--js (via lib:prepare) writes libs/lib/dist/shared, which holds libs/lib/dist/shared of lib:build--b', 'lib | lib:build--b writes libs/lib/dist/shared, which holds libs/lib/dist/shared of lib:build--js (via lib:prepare)', 'lib | lib:check--js declares only negative outputs'];
        const lib = cleaned('lib', {
            'build--js': run({ cache: true, options: { out: 'fresh' }, outputs: ['{projectRoot}/dist/{options.out}'] }),
            'build--b': run({ cache: true, outputs: ['{projectRoot}/dist/shared'] }),
            'check--js': run({ cache: true, outputs: ['!{projectRoot}/dist/**'] }),
            prepare: run({ options: { out: 'shared' }, dependsOn: [{ target: 'build--js', options: 'forward' }] }),
        });
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('reports a cached working directory forwarded from the source configuration', async () => {
        const lib = project('lib', {
            targets: {
                'build--js': run({ cache: true, options: { cwd: '{projectRoot}' }, configurations: { preview: { cwd: '{workspaceRoot}/libs' } }, defaultConfiguration: 'preview' }),
                prepare: run({ options: { cwd: '.' }, configurations: { isolated: { cwd: '../isolated' } }, defaultConfiguration: 'isolated', dependsOn: [{ target: 'build--js', options: 'forward' }] }),
                review: run({ options: { cwd: '../review' }, dependsOn: ['build--js'] }),
            },
        });
        const rows = ['lib | lib:build--js:preview (via lib:prepare:isolated) runs in ../isolated outside the workspace'];
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('reports a hashed task dotenv value and a workspace named runtime input', async () => {
        const rows = ['lib | lib:build--tsc hashes RASM_TASK_DOTENV, whose value names a path tied to this machine', 'lib | lib:build--tsc hashes a runtime command containing a machine-specific path'];
        const lib = project('lib', { targets: { 'build--tsc': run({ cache: true, inputs: ['toolchain', { env: 'RASM_TASK_DOTENV' }] }) } });
        expect(reported(await violations(rule, undefined, { projects: [lib], nxJson: { namedInputs: { toolchain: [{ runtime: `${homedir()}/bin/tsc` }] } }, files: { 'libs/lib/.env.build--tsc': `RASM_TASK_DOTENV=${homedir()}\n` } }), rows)).toStrictEqual(rows);
    });

    it('requires workspace executor inputs to match files', async () => {
        const lib = cleaned(
            'lib',
            {
                'codegen--files': { ...owned(['{workspaceRoot}/libs/tool/**/*']), outputs: [] },
                'codegen--env': { ...owned(['default', { input: 'environment', projects: ['tool'] }]), outputs: [] },
                'codegen--empty': { ...owned([{ input: 'missing', projects: ['tool'] }]), outputs: [] },
            },
            ['index.ts'],
        );
        const provider = tool({ namedInputs: { environment: [{ env: 'RASM_TOOL_MODE' }], missing: ['{projectRoot}/missing.ts'] } });
        const rows = ['lib | lib:codegen--env runs an executor of tool and hashes no input of tool', 'lib | lib:codegen--empty runs an executor of tool and hashes no input of tool'];
        expect(reported(await violations(rule, undefined, { projects: [lib, provider] }), rows)).toStrictEqual(rows);
    });

    it('reports a hashed path from a dotenv file for a nondefault configuration', async () => {
        const lib = project('lib', { targets: { 'build--tsc': run({ cache: true, inputs: [{ env: 'RASM_PREVIEW_PATH' }], configurations: { preview: {} } }) } });
        const rows = ['lib | lib:build--tsc:preview hashes RASM_PREVIEW_PATH, whose value names a path tied to this machine'];
        expect(reported(await violations(rule, undefined, { projects: [lib], files: { 'libs/lib/.env.build--tsc.preview': `RASM_PREVIEW_PATH=${homedir()}\n` } }), rows)).toStrictEqual(rows);
    });

    it('reports outside filesets after Nx expands dependency inputs and project selectors', async () => {
        const lib = project(
            'lib',
            {
                targets: {
                    'build--dependencies': run({ cache: true, inputs: ['^{workspaceRoot}/../external/**'] }),
                    'build--named': run({ cache: true, inputs: ['^outside'] }),
                    'build--selector': run({ cache: true, inputs: [{ input: 'outside', projects: ['tag:fixture'] }] }),
                    'build--transitive': run({ cache: true, inputs: [{ input: 'outside', projects: ['dep'], dependencies: true }] }),
                    'build--local': run({ cache: true, inputs: [{ input: 'inside', projects: ['dep'] }] }),
                },
            },
            ['index.ts'],
            ['dep'],
        );
        const dependency = project('dep', { tags: ['fixture'], namedInputs: { outside: ['{projectRoot}/../../../selected/**'], inside: ['{projectRoot}/../shared/**'] } }, ['index.ts'], ['@fixture/leaf']);
        const leaf = project('@fixture/leaf', { root: 'libs/leaf', namedInputs: { outside: ['{projectRoot}/../../../transitive/**'] } });
        const root = project('root', { root: '.', targets: { 'build--root': run({ cache: true, inputs: ['{projectRoot}/..'] }), 'build--negative': run({ cache: true, inputs: ['{projectRoot}/**', '!{projectRoot}/../ignored/**'] }) } });
        const rows = [
            'lib | lib:build--dependencies hashes ../external/** outside the workspace',
            'lib | lib:build--named hashes libs/dep/../../../selected/** outside the workspace',
            'lib | lib:build--named hashes libs/leaf/../../../transitive/** outside the workspace',
            'lib | lib:build--selector hashes libs/dep/../../../selected/** outside the workspace',
            'lib | lib:build--transitive hashes libs/leaf/../../../transitive/** outside the workspace',
            'root | root:build--root hashes .. outside the workspace',
        ];
        expect(reported(await violations(rule, undefined, { projects: [lib, dependency, leaf, root] }), rows)).toStrictEqual(rows);
    });

    it('keeps commas inside a fileset path', async () => {
        const root = project('root', {
            root: '.',
            targets: {
                'build--inside': run({ cache: true, inputs: ['{projectRoot}/data,../local/**'] }),
                'build--outside': run({ cache: true, inputs: ['{projectRoot}/../outside,archive/**', '{projectRoot}/data,../local/**'] }),
                'check--uncached': run({ inputs: ['{projectRoot}/data', '{projectRoot}/../local/**'] }),
            },
        });
        const rows = ['root | root:build--outside hashes ../outside,archive/** outside the workspace'];
        expect(reported(await checked(root), rows)).toStrictEqual(rows);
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
        expect(reported(await checked(lib, project('root', { root: '.', targets: { clean: { executor: 'nx:noop', dependsOn: ['clean--tsc'] }, 'clean--tsc': { executor: '@rasm/nx:clean', options: { targets: ['build--tsc'] } }, 'build--tsc': run({ cache: true, outputs: ['{projectRoot}'] }) } })), rows)).toStrictEqual(
            rows,
        );
    });

    it('reports a cached task depending on clean', async () => {
        const rows = ['lib | lib:build--tsc is cached and depends on a @rasm/nx:clean task'];
        expect(reported(await checked(cleaned('lib', { 'build--tsc': run({ cache: true, dependsOn: ['prepare'] }), prepare: run({ dependsOn: ['clean--tool'] }) })), rows)).toStrictEqual(rows);
    });

    it('reports declared outputs when the clean target naming them is unreachable from clean', async () => {
        const rows = ['lib | lib:build--tsc is cached and declares outputs no @rasm/nx:clean target of lib names'];
        const lib = project('lib', { targets: { clean: { executor: 'nx:noop' }, 'clean--tsc': { executor: '@rasm/nx:clean', options: { targets: ['build--tsc'] } }, 'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist'] }) } });
        const foreign = project('foreign', { targets: { clean: { executor: 'nx:noop', dependsOn: ['lib:clean--tsc'] } } });
        expect(reported(await checked(lib, foreign), rows)).toStrictEqual(rows);
    });

    it('rejects caching a destructive clean executor', async () => {
        const lib = project('lib', { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } });
        const rows = ['lib | lib:clean caches a destructive clean task'];
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('uses the options of the edge that first schedules a clean executor', async () => {
        const lib = project('lib', {
            targets: {
                clean: { executor: 'nx:noop', options: { targets: ['build--tsc'] }, dependsOn: [{ target: 'clean--tsc', options: 'forward' }, 'relay'] },
                relay: { executor: 'nx:noop', options: { targets: [] }, dependsOn: [{ target: 'clean--tsc', options: 'forward' }] },
                'clean--tsc': { executor: '@rasm/nx:clean', options: { targets: [] } },
                'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist'] }),
            },
        });
        await expect(checked(lib)).resolves.toStrictEqual([]);
    });

    it('allows a workspace without the Rasm clean convention by default', async () => {
        const lib = project('lib', { targets: { 'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist'] }) } });
        await expect(violations(rule, undefined, { projects: [lib], files: { '.gitignore': 'dist/\n' } })).resolves.toStrictEqual([]);
    });

    it('requires output paths to be ignored by Git when Nx alone ignores them', async () => {
        const rows = ['lib | lib:build--tsc writes libs/lib/generated, which git does not ignore'];
        const lib = cleaned('lib', { 'build--tsc': run({ cache: true, outputs: ['{projectRoot}/generated'] }) });
        expect(reported(await violations(rule, undefined, { projects: [lib], files: { '.nxignore': '**/generated/' } }), rows)).toStrictEqual(rows);
    });

    it('attributes an invalid output to its target while checking other targets', async () => {
        const rows = ['lib | lib:build--tsc has invalid outputs', 'lib | lib:build--glob has invalid outputs', 'lib | lib:check--tsc writes libs/lib/src, which git does not ignore'];
        const lib = cleaned('lib', {
            'build--tsc': run({ cache: true, outputs: ['dist'] }),
            'build--glob': run({ cache: true, outputs: ['{projectRoot}/dist/['] }),
            'check--tsc': run({ cache: true, outputs: ['{projectRoot}/src'] }),
        });
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('keeps independent output findings when Nx rejects the task graph', async () => {
        const rows = ['workspace | Nx could not plan the task graph. lib has a dependsOn entry using projects:', 'lib | lib:check--tsc writes libs/lib/src, which git does not ignore'];
        const lib = cleaned('lib', {
            'build--tsc': run({ dependsOn: [{ projects: 'dependencies', target: 'build' }] }),
            'check--tsc': run({ cache: true, outputs: ['{projectRoot}/src'] }),
        });
        const { data, error } = await resolveRule({ rule: './tools/conformance/task-graph/index.ts', options: { requireCleanCoverage: true } });
        assert(data !== null, String(error));
        const { ruleResults } = await withWorkspace({ projects: [lib] }, (workspace) => conformanceRulesRunner({ ...workspace, loadedRules: [data], applyFixGenerators: false }));
        expect(
            reported(
                ruleResults.flatMap(({ details }) => details.violations),
                rows,
            ),
        ).toStrictEqual(rows);
    });

    it('reports cached outputs git tracks under a configuration or holding another cached output, an output outside the workspace, and a cached target no clean target names', async () => {
        const rows = [
            'lib | lib:build--tsc:inplace writes libs/lib/src, which git does not ignore',
            'lib | lib:build--tsc writes ../escaped outside the workspace',
            'lib | lib:build--tsc:inplace writes ../escaped outside the workspace',
            'lib | lib:check--tsc writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/packed of lib:pack--tsc',
            'bare | bare:build--tsc is cached and declares outputs no @rasm/nx:clean target of bare names',
        ];
        const lib = cleaned(
            'lib',
            {
                'build--tsc': run({ cache: true, outputs: ['{projectRoot}/{options.out}', '{workspaceRoot}/../../escaped'], options: { out: 'dist' }, configurations: { inplace: { out: 'src' } } }),
                'check--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }),
                'pack--tsc': run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'] }),
            },
            ['src/index.ts'],
        );
        expect(reported(await checked(lib, project('bare', { targets: { 'build--tsc': run({ cache: true, outputs: ['{projectRoot}/dist'] }) } })), rows)).toStrictEqual(rows);
    });

    it('reports a machine path in the configuration of a project a cached task hashes or in cached inputs, a path outside the workspace in a cached target, a hashed variable naming this machine, and a cached task hashing no input of its workspace executor', async () => {
        stubbed('RASM_CONFORMANCE_HOME', homedir());
        const rows = [
            'lib | lib:codegen--tool runs an executor of tool and hashes no input of tool',
            'lib | lib:build--tsc hashes ../shared/** outside the workspace',
            `lib | lib:build--tsc.inputs.2.runtime holds ${homedir()}/bin/tsc --version, which names a folder of this machine`,
            `lib | lib:build--tsc.options.cwd holds ${tmpdir()}, which names a folder of this machine`,
            `lib | lib:build--tsc runs in ${tmpdir()} outside the workspace`,
            `lib | lib:build--tsc:release runs in ${tmpdir()} outside the workspace`,
            `lib | lib:serve.options.command holds node ${homedir()}/serve.js`,
            `tool | tool.namedInputs.scratch.0 holds ${tmpdir()}/**`,
            `tool | tool:serve.options.command holds node ${homedir()}/serve.js`,
            'lib | lib:build--tsc hashes RASM_CONFORMANCE_HOME, whose value names a path tied to this machine',
        ];
        const lib = cleaned(
            'lib',
            {
                'build--tsc': run({
                    cache: true,
                    inputs: ['{workspaceRoot}/../shared/**', { input: 'default', projects: ['tool'] }, { runtime: `${homedir()}/bin/tsc --version` }, { env: 'RASM_CONFORMANCE_HOME' }],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                    options: { cwd: tmpdir() },
                    configurations: { release: {} },
                }),
                'codegen--tool': owned(['default']),
                serve: run({ options: { command: `node ${homedir()}/serve.js` } }),
            },
            ['index.ts'],
        );
        const used = tool({ namedInputs: { scratch: [`${tmpdir()}/**`] }, targets: { serve: run({ options: { command: `node ${homedir()}/serve.js` } }) } });
        expect(reported(await checked(lib, used), rows)).toStrictEqual(rows);
    });
});
