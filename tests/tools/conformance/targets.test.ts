import type { TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/targets/rule';
import { describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string, inputs?: TargetConfiguration['inputs']): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }], ...(inputs === undefined ? {} : { inputs }) });

const checked = reported(rule, undefined);

const app = { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean' }, test: run(), build: run() } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('accepts collapsed member targets without --tool suffixes, valid options, dependsOn entries Nx resolves, and tool-target dependencies', async () => {
        const lib = {
            targets: {
                build: run({
                    inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                    dependsOn: ['^build', 'codegen--*', { projects: '*', target: 'clean' }, 'app:codegen--cf', { projects: ['app'], target: 'codegen--*' }],
                    configurations: { watch: { command: 'tsc --watch' } },
                }),
                check: run({ dependsOn: ['build'], inputs: ['default', '^default'] }),
                fix: run({ dependsOn: ['build'] }),
                test: run({ dependsOn: ['build'] }),
                pack: run({ dependsOn: ['build'] }),
                install: run({ dependsOn: ['pack'] }),
                clean: { executor: '@rasm/nx:clean' },
                attach: { executor: '@rasm/nx:attach', dependsOn: ['pack'] },
                noop: { executor: 'nx:noop', dependsOn: ['build'] },
                upgrade: aggregate('upgrade'),
                'upgrade--tool': run(),
            },
        };

        await expect(checked({ projects: { app, lib } }, [])).resolves.toStrictEqual([]);
    });

    it('reports a project outside the project schema beside a valid project, and options outside their executor schema under each configuration', async () => {
        const rows = ['lib | project/targets/build/dependsOn', 'lib | lib:build:broken ', 'lib | lib:missing '];

        await expect(checked({ projects: { lib: { targets: { build: run({ dependsOn: [{ target: 'build', projects: ['app'], dependencies: true }], configurations: { broken: { parallel: 'yes' } } }), missing: { executor: '@rasm/absent:run' } } }, app } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports dependsOn entries naming a target their own project, their named projects, or the projects a pattern selects lack, a pattern no target of its named projects matches, and a pattern no target matches', async () => {
        const rows = [
            'lib | lib:test dependsOn "install" names no target',
            'lib | lib:test dependsOn "missing--*" names no target',
            'lib | lib:test dependsOn {"projects":["app"],"target":"pack"} names no target',
            'lib | lib:test dependsOn {"projects":["app"],"target":"build--*"} names no target',
            'lib | lib:test dependsOn {"projects":"*","target":"install"} names no target',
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

        await expect(checked({ projects: { app, lib } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports cached nx-release-publish targets', async () => {
        const rows = ['lib | lib:nx-release-publish is cached, drop cache on a release publish target'];

        await expect(checked({ projects: { app, valid: { targets: { 'nx-release-publish': run() } }, lib: { targets: { 'nx-release-publish': run({ cache: true }) } } } }, rows)).resolves.toStrictEqual(rows);
    });
});
