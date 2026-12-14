import { resolveRule } from '@nx/conformance/resolve-rule';
import type { TargetConfiguration } from '@nx/devkit';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = (pattern: RegExp): unknown => expect.stringMatching(pattern);

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string): TargetConfiguration => ({ executor: 'nx:noop', inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }], dependsOn: [{ target: `${name}--*`, params: 'forward' }] });

const loaded = await resolveRule({ rule: './tools/conformance/targets/rule.ts' });
assert(loaded.data !== null, String(loaded.error));
const checked = reported(loaded.data.ruleModule, undefined);

const app = { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean', inputs: [] }, test: run(), build: run() } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('counts parsed shell commands and ignores separators in comments and here-documents', async () => {
        const file = 'libs/lib/package.json';

        await expect(
            checked({
                projects: { lib: {} },
                files: {
                    [file]: {
                        nx: {
                            targets: {
                                background: 'echo a & echo b',
                                pipeline: 'echo a | cat',
                                terminated: 'echo a; # && is a comment',
                                heredoc: 'cat <<EOF\na && b; c\nEOF\n',
                            },
                        },
                    },
                },
            }),
        ).resolves.toStrictEqual([
            { sourceProject: 'lib', file, message: 'nx.targets.background contains a multi-command shell string' },
            { sourceProject: 'lib', file, message: 'nx.targets.pipeline contains a multi-command shell string' },
        ]);
    });

    it('checks base options even when the default configuration overrides them', async () => {
        const violations = await checked({
            projects: {
                cli: { targets: { deploy: { executor: 'nx:run-commands', options: { command: 'echo deploy', parallel: 'yes' }, defaultConfiguration: 'preview', configurations: { preview: { parallel: true } } } } },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'cli', message: matching(/^cli:deploy .*parallel/su) }]);
    });

    it('only accepts configurations and explicit targets defined by the project itself', async () => {
        const violations = await checked({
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

    it('accepts collapsed targets, valid options, resolved dependsOn entries, executor-less grouping targets, and single commands with quoted separators', async () => {
        const lib = {
            targets: {
                build: run({
                    inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                    dependsOn: ['^build', 'codegen--*', { projects: '*', target: 'clean' }, 'app:codegen--cf', { projects: ['app'], target: 'codegen--*' }],
                    defaultConfiguration: 'watch',
                    configurations: { watch: { command: 'tsc --watch' } },
                }),
                group: { dependsOn: ['build'] },
                clean: { executor: '@rasm/nx:clean', inputs: [] },
                attach: { executor: '@rasm/nx:attach', dependsOn: ['build'] },
                noop: { executor: 'nx:noop', inputs: [] },
                upgrade: aggregate('upgrade'),
                'upgrade--tool': run(),
            },
        };

        await expect(
            checked({
                projects: { app, lib },
                files: {
                    'libs/lib/package.json': {
                        name: '@test/lib',
                        nx: { targets: { query: { command: "jq '.a; .b' input.json" }, find: { command: String.raw`find . -name '*.ts' -exec echo {} \;` } } },
                    },
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('reports project schema errors, invalid executor options per configuration, and dangling defaultConfiguration', async () => {
        const expected = [
            { sourceProject: 'lib', message: matching(/^project\/targets\/build\/dependsOn/u) },
            { sourceProject: 'lib', message: matching(/^lib:build:broken /u) },
            { sourceProject: 'lib', message: matching(/^lib:missing /u) },
            { sourceProject: 'lib', message: 'lib:build defaultConfiguration "absent" is not defined in configurations' },
        ];

        const violations = await checked({
            projects: {
                lib: {
                    targets: {
                        build: run({
                            dependsOn: [{ target: 'build', projects: ['app'], dependencies: true }],
                            defaultConfiguration: 'absent',
                            configurations: { broken: { parallel: 'yes' } },
                        }),
                        missing: { executor: '@rasm/absent:run' },
                    },
                },
                app,
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports projects-form dependsOn entries naming no existing target while accepting self and dependency entries Nx skips when the target is absent', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:test dependsOn {"projects":["app"],"target":"pack"} names no target, name an existing one or drop it' },
            { sourceProject: 'lib', message: 'lib:test dependsOn {"projects":["app"],"target":"build--*"} names no target, name an existing one or drop it' },
            { sourceProject: 'lib', message: 'lib:test dependsOn {"projects":"*","target":"install"} names no target, name an existing one or drop it' },
        ];
        const lib = {
            targets: {
                test: run({
                    dependsOn: ['install', '^compile', '^compile--tsc', 'missing--*', { dependencies: true, target: 'install' }, { projects: ['app'], target: 'pack' }, { projects: ['app'], target: 'build--*' }, { projects: '*', target: 'install' }, 'build', '^test', '^build'],
                }),
                build: run(),
                check: run({ cache: true }),
            },
        };

        const violations = await checked({ projects: { app, lib } });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports cached release-publish targets by name or executor and declared multi-command shell strings', async () => {
        const expected = [
            { sourceProject: 'named', message: 'named:nx-release-publish is cached, drop cache on a release publish target' },
            { sourceProject: 'custom', message: 'custom:publish is cached, drop cache on a release publish target' },
            { sourceProject: 'nxjs', message: 'nxjs:publish is cached, drop cache on a release publish target' },
            { sourceProject: 'pkg', file: 'libs/pkg/package.json', message: 'nx.targets.codegen contains a multi-command shell string' },
            { sourceProject: 'pkg', file: 'libs/pkg/package.json', message: 'nx.targets.shorthand contains a multi-command shell string' },
            { sourceProject: 'proj', file: 'libs/proj/project.json', message: 'targets.deploy contains a multi-command shell string' },
            { sourceProject: 'proj', file: 'libs/proj/project.json', message: 'targets.batch contains a multi-command shell string' },
            { sourceProject: 'proj', file: 'libs/proj/project.json', message: 'targets.configured contains a multi-command shell string' },
        ];

        const violations = await checked({
            projects: {
                app,
                valid: { targets: { 'nx-release-publish': run() } },
                named: { targets: { 'nx-release-publish': run({ cache: true }) } },
                custom: { targets: { publish: { executor: '@rasm/nx:release-publish', cache: true, options: { commands: ['echo ok'] } } } },
                nxjs: { targets: { publish: { executor: '@nx/js:release-publish', cache: true } } },
                pkg: { targets: {} },
                proj: { targets: {} },
            },
            files: {
                'libs/pkg/package.json': { name: '@test/pkg', nx: { targets: { codegen: { command: 'echo a && echo b' }, shorthand: 'echo a || echo b' } } },
                'libs/proj/project.json': {
                    targets: {
                        deploy: { options: { command: 'step1; step2' } },
                        batch: { options: { commands: [{ command: 'line1\nline2' }] } },
                        configured: { configurations: { ci: { commands: ['first && second'] } } },
                    },
                },
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('rejects unbounded clean and noop inputs, disconnected aggregates and uncached checks', async () => {
        const expected = [
            { sourceProject: 'bad', message: 'bad:clean uses @rasm/nx:clean without inputs: [], set inputs: [] so Nx does not hash all external dependencies' },
            { sourceProject: 'bad', message: "bad:check must declare its tools' inputs and limit externalDependencies for affected selection" },
            { sourceProject: 'bad', message: 'bad:noop-nonempty uses nx:noop without inputs: [], set inputs: [] so Nx does not hash all external dependencies' },
            { sourceProject: 'bad', message: 'bad:check--conformance omits cache: true, enable caching on deterministic check targets' },
            { sourceProject: 'leaf', message: 'leaf:check omits cache: true, enable caching on deterministic check targets' },
        ];

        const violations = await checked({
            projects: {
                bad: {
                    targets: {
                        clean: { executor: '@rasm/nx:clean' },
                        check: { executor: 'nx:noop', inputs: [], dependsOn: ['check--*'] },
                        'noop-nonempty': { executor: 'nx:noop', inputs: ['default'] },
                        'check--conformance': run(),
                    },
                },
                leaf: { targets: { check: run() } },
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });
});
