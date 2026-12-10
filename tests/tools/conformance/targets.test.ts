import type { TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/targets/rule';
import { describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = (pattern: RegExp): unknown => expect.stringMatching(pattern);

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string, inputs?: TargetConfiguration['inputs']): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }], ...(inputs === undefined ? {} : { inputs }) });

const checked = reported(rule, undefined);

const app = { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean' }, test: run(), build: run() } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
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
                clean: { executor: '@rasm/nx:clean' },
                attach: { executor: '@rasm/nx:attach', dependsOn: ['build'] },
                noop: { executor: 'nx:noop', dependsOn: ['build'] },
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

    it('reports dependsOn entries naming no existing target while accepting workspace-known optional self-globs and dependency targets', async () => {
        const expected = [
            { sourceProject: 'lib', message: 'lib:test dependsOn "install" names no target, name an existing one or drop it' },
            { sourceProject: 'lib', message: 'lib:test dependsOn "missing--*" names no target, name an existing one or drop it' },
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
                check: run(),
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
});
