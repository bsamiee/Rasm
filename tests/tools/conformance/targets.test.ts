import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/targets';
import { describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string, inputs?: TargetConfiguration['inputs']): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }], ...(inputs === undefined ? {} : { inputs }) });

const checked = (...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { projects });

const app = project('app', { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean' }, test: run(), build: run() } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('accepts collapsed member targets without --tool suffixes, valid options, dependsOn entries Nx resolves, and tool-target dependencies', async () => {
        const lib = project('lib', {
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
                shorthand: { command: 'true' },
                noop: { dependsOn: ['build'] },
                upgrade: aggregate('upgrade'),
                'upgrade--tool': run(),
            },
        });

        await expect(checked(app, lib)).resolves.toStrictEqual([]);
    });

    it('reports a project outside the project schema beside a valid project, and options outside their executor schema under each configuration', async () => {
        const rows = ['lib | lib data/targets/build/dependsOn', 'lib | lib:build:broken ', 'lib | lib:missing '];
        const lib = project('lib', { targets: { build: run({ dependsOn: [{ target: 'build', projects: ['app'], dependencies: true }], configurations: { broken: { parallel: 'yes' } } }), missing: { executor: '@rasm/absent:run' } } });

        expect(reported(await checked(lib, app), rows)).toStrictEqual(rows);
    });

    it('reports dependsOn entries naming a target their own project, their named projects, or the projects a pattern selects lack, a pattern no target of its named projects matches, and a pattern no target matches', async () => {
        const rows = [
            'lib | lib:test dependsOn "install" names no target',
            'lib | lib:test dependsOn "missing--*" names no target',
            'lib | lib:test dependsOn {"projects":["app"],"target":"pack"} names no target',
            'lib | lib:test dependsOn {"projects":["app"],"target":"build--*"} names no target',
            'lib | lib:test dependsOn {"projects":"*","target":"install"} names no target',
        ];
        const lib = project('lib', {
            targets: {
                test: run({
                    dependsOn: ['install', '^compile', '^compile--tsc', 'missing--*', { dependencies: true, target: 'install' }, { projects: ['app'], target: 'pack' }, { projects: ['app'], target: 'build--*' }, { projects: '*', target: 'install' }, 'build', '^test', '^build'],
                }),
                build: run(),
                check: run(),
            },
        });

        expect(reported(await checked(app, lib), rows)).toStrictEqual(rows);
    });

    it('reports a target depending on a target that forwards the parameters of the run to its tool targets, by name or across graph edges, without flagging non-forwarding bare member targets', async () => {
        const rows = ['lib | lib:build depends on build,', 'lib | lib:check depends on codegen,', 'indirect | indirect:build depends on build,'];
        const root = project('root', { root: '.', targets: { check: aggregate('check'), 'check--cpp': run() } });
        const leaf = project('leaf', { targets: { check: run() } });
        const peer = project('peer', { targets: { build: aggregate('build'), 'build--tsc': run() } });
        const bridge = project('bridge', { targets: { check: run() } }, ['project.json'], ['peer']);
        const shield = project('shield', { targets: { build: run() } }, ['project.json'], ['peer']);
        const lib = project('lib', { targets: { build: run({ dependsOn: ['^build'] }), check: run({ dependsOn: ['app:codegen', 'leaf:check'] }) } }, ['project.json'], ['peer']);
        const indirect = project('indirect', { targets: { build: run({ dependsOn: ['^build'] }) } }, ['project.json'], ['bridge']);
        const shielded = project('shielded', { targets: { build: run({ dependsOn: ['^build'] }) } }, ['project.json'], ['shield']);
        const consumer = project('consumer', { targets: { check: run({ dependsOn: ['^check'] }) } }, ['project.json'], ['leaf']);

        expect(reported(await checked(root, app, leaf, peer, bridge, shield, lib, indirect, shielded, consumer), rows)).toStrictEqual(rows);
    });

    it('reports broken workspace edges, dangling implicitDependencies, cached continuous targets, and cached nx-release-publish targets', async () => {
        const rows = [
            'lib | lib depends on deleted, which no project or external node in the workspace graph provides',
            'lib | lib implicitDependencies entry "" names no project in the workspace',
            'lib | lib implicitDependencies entry "!" names no project in the workspace',
            'lib | lib implicitDependencies entry "ghost" names no project in the workspace',
            'lib | lib implicitDependencies entry "!also-ghost" names no project in the workspace',
            'lib | lib implicitDependencies entry "missing-*" names no project in the workspace',
            'lib | lib:serve is continuous and cached, drop cache on a continuous target',
            'lib | lib:nx-release-publish is cached, drop cache on a release publish target',
        ];
        const valid = project('valid', {
            implicitDependencies: ['app', 'ap*'],
            targets: { watch: run({ continuous: true }), 'nx-release-publish': run() },
        });
        const lib = project('lib', {
            implicitDependencies: ['', '!', 'ghost', '!also-ghost', 'missing-*', 'app', 'ap*'],
            targets: {
                serve: run({ continuous: true, cache: true }),
                'nx-release-publish': run({ cache: true }),
            },
        });

        const found = await violations(rule, undefined, {
            projects: [app, valid, lib],
            dependencies: { lib: [{ source: 'lib', target: 'deleted', type: 'implicit' }] },
        });

        expect(reported(found, rows)).toStrictEqual(rows);
    });
});
