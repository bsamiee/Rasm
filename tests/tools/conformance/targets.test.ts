import targetsRule from '@rasm/conformance/targets/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const run = (target: Record<string, unknown> = {}) => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

// --- [TESTS] ---------------------------------------------------------------------------

describe('targets', () => {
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

    it('accepts absent implicit dependencies in a workspace without their targets', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, { projects: { app: { targets: { codegen: run() } }, lib: { targets: { test: run({ dependsOn: ['^build-cpp', 'codegen-*', '^codegen', 'codegen', 'build', '^test', '^build'] }), build: run() } } } });

        expect(violations).toStrictEqual([]);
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

    it('refuses commands on a target that runs none and accepts one grouping others', async ({ workspace }) => {
        const violations = await runRule(workspace, targetsRule, undefined, {
            projects: {
                lib: {
                    targets: {
                        base: { executor: 'nx:noop', options: { command: 'echo base' } },
                        named: { executor: 'nx:noop', configurations: { release: { commands: ['echo release'] } } },
                        check: { executor: 'nx:noop', dependsOn: [{ target: 'check--*', params: 'forward' }], configurations: { ci: {} } },
                        'check--lint': run(),
                    },
                },
            },
        });

        expect(violations).toStrictEqual(['lib:base', 'lib:named'].map((task) => ({ sourceProject: 'lib', message: `${task} runs nx:noop and states commands it never runs, give them an executor or drop them` })));
    });

    it('accepts input kinds, wildcard and cross-project dependsOn forms, and targets without an executor', async ({ workspace }) => {
        await expect(
            runRule(workspace, targetsRule, undefined, {
                projects: {
                    app: { targets: { codegen: { executor: 'nx:noop', inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }], dependsOn: [{ target: 'codegen-*', params: 'forward' }] }, 'codegen-cf': run(), clean: { executor: '@rasm/nx:clean', inputs: [] }, build: run() } },
                    lib: {
                        targets: {
                            build: run({
                                inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                                dependsOn: ['^build', 'codegen-*', { projects: '*', target: 'clean' }, 'app:codegen-cf', { projects: ['app'], target: 'codegen-*' }],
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
});
