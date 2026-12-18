import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import targetsRule from '@rasm/conformance/targets/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Record<string, unknown> = {}) => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('counts parsed shell commands and ignores separators in quotes, comments, and here-documents', async ({ workspace }) => {
        const file = 'libs/lib/package.json';
        const targets = { background: 'echo a & echo b', pipeline: 'echo a | cat', terminated: 'echo a; # && is a comment', heredoc: 'cat <<EOF\na && b; c\nEOF\n', quoted: "jq '.a; .b' input.json", escaped: String.raw`find . -name '*.ts' -exec echo {} \;` };

        await expect(runRule(workspace, targetsRule, undefined, { projects: { lib: {} }, files: { [file]: { nx: { targets } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', file, message: 'nx.targets.background contains a multi-command shell string' },
            { sourceProject: 'lib', file, message: 'nx.targets.pipeline contains a multi-command shell string' },
        ]);
    });

    it('finds command strings in each place package.json and project.json declare them', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: { manifest: {}, configuration: {} },
            files: {
                'libs/manifest/package.json': { nx: { targets: { command: { command: 'echo a && echo b' }, shorthand: 'echo a || echo b' } } },
                'libs/configuration/project.json': { targets: { options: { options: { command: 'step1; step2' } }, commands: { options: { commands: [{ command: 'line1\nline2' }] } }, configurations: { configurations: { ci: { commands: ['first && second'] } } } } },
            },
        });

        expect(violations).toStrictEqual([
            ...['command', 'shorthand'].map((target) => ({ sourceProject: 'manifest', file: 'libs/manifest/package.json', message: `nx.targets.${target} contains a multi-command shell string` })),
            ...['options', 'commands', 'configurations'].map((target) => ({ sourceProject: 'configuration', file: 'libs/configuration/project.json', message: `targets.${target} contains a multi-command shell string` })),
        ]);
    });

    it('checks base options that the default configuration overrides', async ({ workspace }) => {
        const parallel: unknown = expect.stringMatching(/^cli:deploy .*parallel/sv);

        await expect(runRule(workspace, targetsRule, undefined, { projects: { cli: { targets: { deploy: run({ options: { command: 'echo deploy', parallel: 'yes' }, defaultConfiguration: 'preview', configurations: { preview: { parallel: true } } }) } } } })).resolves.toStrictEqual([
            { sourceProject: 'cli', message: parallel },
        ]);
    });

    it('refuses configurations and project targets that name inherited object members', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: {
                app: { targets: { build: run() } },
                lib: {
                    targets: {
                        test: run({
                            defaultConfiguration: 'toString',
                            configurations: {},
                            dependsOn: [
                                { projects: ['app'], target: 'toString' },
                                { projects: ['app'], target: 'build' },
                            ],
                        }),
                    },
                },
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'lib', message: 'lib:test defaultConfiguration "toString" is not defined in configurations' },
            { sourceProject: 'lib', message: 'lib:test dependsOn {"projects":["app"],"target":"toString"} names no target, name an existing one or drop it' },
        ]);
    });

    it('refuses dependsOn entries no target in the workspace answers', async ({ workspace }) => {
        const absent = ['^biuld', 'comiple', 'missing--*'];
        const violations = await runRule(workspace, targetsRule, undefined, { projects: { app: { targets: { codegen: run() } }, lib: { targets: { test: run({ dependsOn: [...absent, '^codegen', 'codegen', 'build', '^test', '^build'] }), build: run() } } } });

        expect(violations).toStrictEqual(absent.map((entry) => ({ sourceProject: 'lib', message: `lib:test dependsOn "${entry}" names no target, name an existing one or drop it` })));
    });

    it('refuses continuous targets that are cached or serialized beside their dependents', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: {
                server: { targets: { serve: run({ continuous: true, cache: true }), serial: run({ continuous: true, parallelism: false }), live: run({ continuous: true }) } },
                client: { targets: { e2e: run({ parallelism: false, dependsOn: [{ projects: ['server'], target: 'live' }] }), watch: run({ dependsOn: [{ projects: ['server'], target: 'serial' }] }) } },
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'server', message: 'server:serve sets both continuous: true and cache: true, drop cache on a continuous target' },
            { sourceProject: 'client', message: 'client:e2e sets parallelism: false while depending on continuous target server:live, enable parallelism or drop that dependency' },
            { sourceProject: 'server', message: 'server:serial is continuous with parallelism: false while depended on by client:watch, enable parallelism on the continuous target' },
        ]);
    });

    it('refuses cached builds without outputs and cached packs with none, and accepts a build that states it has none', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: {
                bad: { targets: { build: run({ cache: true }), 'pack--empty': run({ cache: true, outputs: [] }), pack: run({ cache: true }) } },
                good: {
                    targets: {
                        build: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/good'] }),
                        'build--rlib': run({ cache: true, outputs: [] }),
                        pack: run({ cache: true, options: { command: 'true', outputPath: '.artifacts/pack' } }),
                        'pack--yak': run({ cache: true, options: { command: 'true', outputs: ['.artifacts/yak/*.yak'] } }),
                        'build--all': { executor: 'nx:noop', cache: true, inputs: [{ externalDependencies: [] }], dependsOn: ['build'] },
                    },
                },
            },
        });

        expect(violations).toStrictEqual(['build', 'pack--empty', 'pack'].map((target) => ({ sourceProject: 'bad', message: `bad:${target} is cached with empty or missing outputs, declare outputs or disable cache` })));
    });

    it('refuses a cached release publish target found by name or by executor', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: {
                uncached: { targets: { 'nx-release-publish': run() } },
                named: { targets: { 'nx-release-publish': run({ cache: true }) } },
                custom: { targets: { publish: { executor: '@rasm/nx:release-publish', cache: true, options: { commands: ['echo ok'] } } } },
                library: { targets: { publish: { executor: '@nx/js:release-publish', cache: true } } },
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'named', message: 'named:nx-release-publish is cached, drop cache on a release publish target' },
            { sourceProject: 'custom', message: 'custom:publish is cached, drop cache on a release publish target' },
            { sourceProject: 'library', message: 'library:publish is cached, drop cache on a release publish target' },
        ]);
    });

    it('refuses uncached checks and aggregates that limit no external dependency', async ({ workspace }) => {
        await expect(runRule(workspace, targetsRule, undefined, { projects: { lib: { targets: { check: { executor: 'nx:noop', inputs: [], dependsOn: ['check--*'] }, 'check--types': run() } }, leaf: { targets: { check: run() } } } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: "lib:check must declare its tools' inputs and limit externalDependencies for affected selection" },
            { sourceProject: 'lib', message: 'lib:check--types omits cache: true, enable caching on deterministic check targets' },
            { sourceProject: 'leaf', message: 'leaf:check omits cache: true, enable caching on deterministic check targets' },
        ]);
    });

    it('accepts input kinds, wildcard and cross-project dependsOn forms, and targets without an executor', async ({ workspace }) => {
        await expect(
            runRule(workspace, targetsRule, undefined, {
                projects: {
                    app: { targets: { codegen: { executor: 'nx:noop', inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }], dependsOn: [{ target: 'codegen--*', params: 'forward' }] }, 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean', inputs: [] }, build: run() } },
                    lib: {
                        targets: {
                            build: run({
                                inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                                dependsOn: ['^build', 'codegen--*', { projects: '*', target: 'clean' }, 'app:codegen--cf', { projects: ['app'], target: 'codegen--*' }],
                                defaultConfiguration: 'watch',
                                configurations: { watch: { command: 'tsc --watch' } },
                            }),
                            group: { dependsOn: ['build'] },
                            attach: { executor: '@rasm/nx:attach', dependsOn: ['build'] },
                            idle: { executor: 'nx:noop', inputs: [] },
                        },
                    },
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('sets empty inputs on every cleaner and idle aggregate a manifest declares', async ({ workspace }) => {
        const file = 'libs/lib/package.json';
        const manifest = { name: '@test/lib', nx: { targets: { clean: { executor: '@rasm/nx:clean' }, idle: { executor: 'nx:noop', inputs: ['default'] } } } };

        await expect(runRule(workspace, targetsRule, undefined, { projects: { lib: { targets: manifest.nx.targets } }, files: { [file]: manifest } })).resolves.toStrictEqual([
            { sourceProject: 'lib', message: 'lib:clean uses @rasm/nx:clean without inputs: [], set inputs: [] so Nx does not hash all external dependencies' },
            { sourceProject: 'lib', message: 'lib:idle uses nx:noop without inputs: [], set inputs: [] so Nx does not hash all external dependencies' },
        ]);

        const fixed = readJsonFile<typeof manifest>(join(workspace.root, file));

        expect(fixed).toStrictEqual({ name: '@test/lib', nx: { targets: { clean: { executor: '@rasm/nx:clean', inputs: [] }, idle: { executor: 'nx:noop', inputs: [] } } } });
        await expect(runRule(workspace, targetsRule, undefined, { projects: { lib: { targets: fixed.nx.targets } } })).resolves.toStrictEqual([]);
    });
});
