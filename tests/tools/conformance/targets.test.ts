import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/targets';
import { describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string, inputs?: TargetConfiguration['inputs']): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }], ...(inputs === undefined ? {} : { inputs }) });

const checked = (...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { projects });

const app = project('app', { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: aggregate('clean'), 'clean--docker': run(), test: aggregate('test'), 'test--vitest': run() } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('accepts valid options, dependsOn entries Nx resolves, and nx:noop aggregates reading exactly the inputs Nx reads for their tool targets, its default inputs for a tool stating none', async () => {
        const lib = project('lib', {
            targets: {
                build: aggregate('build', ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts', transitive: true }]),
                'build--tsc': run({
                    inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                    dependsOn: ['^build--*', 'codegen--*', { projects: '*', target: 'clean--docker' }, 'app:codegen--cf'],
                    configurations: { watch: { command: 'tsc --watch' } },
                }),
                check: { executor: 'nx:noop', dependsOn: [{ target: 'check--*', params: 'forward', projects: ['lib'] }], inputs: ['default', '^default'] },
                'check--tsc': run({ dependsOn: ['build--tsc'] }),
            },
        });
        await expect(checked(app, lib)).resolves.toStrictEqual([]);
    });

    it('reports a project outside the project schema beside a valid project, and options outside their executor schema under each configuration', async () => {
        const rows = ['lib | lib data/targets/build/dependsOn', 'lib | lib:build:broken ', 'lib | lib:missing '];
        const lib = project('lib', { targets: { build: run({ dependsOn: [{ target: 'build', projects: ['app'], dependencies: true }], configurations: { broken: { parallel: 'yes' } } }), missing: { executor: '@rasm/absent:run' } } });
        expect(reported(await checked(lib, app), rows)).toStrictEqual(rows);
    });

    it('reports dependsOn entries naming a target their own project, their named projects, the projects a pattern selects, or every project lacks', async () => {
        const rows = [
            'lib | lib:test--vitest dependsOn "install--docker" names no target',
            'lib | lib:test--vitest dependsOn "^build--dotnet" names no target',
            'lib | lib:test--vitest dependsOn "^check--clipy" names no target',
            'lib | lib:test--vitest dependsOn "^compile" names no target',
            'lib | lib:test--vitest dependsOn "^compile--tsc" names no target',
            'lib | lib:test--vitest dependsOn "missing--*" names no target',
            'lib | lib:test--vitest dependsOn {"dependencies":true,"target":"install--docker"} names no target',
            'lib | lib:test--vitest dependsOn {"projects":["app"],"target":"build--tsc"} names no target',
            'lib | lib:test--vitest dependsOn {"projects":"*","target":"install--docker"} names no target',
        ];
        const lib = project('lib', {
            targets: {
                test: aggregate('test'),
                'test--vitest': run({
                    dependsOn: ['install--docker', '^compile', '^compile--tsc', 'missing--*', { dependencies: true, target: 'install--docker' }, { projects: ['app'], target: 'build--tsc' }, { projects: '*', target: 'install--docker' }, 'build--tsc', '^test--vitest', '^build--dotnet', '^check--clipy'],
                }),
                build: aggregate('build'),
                'build--tsc': run(),
                check: aggregate('check'),
                'check--tsc': run(),
            },
        });
        expect(reported(await checked(app, lib), rows)).toStrictEqual(rows);
    });

    it('reports a tool target without the aggregate other projects forward to it, an aggregate without tools or running a command, an input one side reads alone, and a target depending on an aggregate', async () => {
        const rows = [
            'lib | lib holds pack--pnpm and no pack target',
            'lib | lib test runs no target matching test--*',
            'lib | lib build runs nx:run-commands after ["^build"]',
            'lib | lib build lacks input {"input":"production","dependencies":true} of build--tsc',
            'lib | lib build reads input {"fileset":"{workspaceRoot}/README.md"} no target matching build--* reads',
            'lib | lib build depends on build,',
            'lib | lib build--tsc depends on codegen,',
        ];
        const lib = project('lib', {
            targets: {
                'pack--pnpm': run(),
                test: aggregate('test'),
                build: run({ dependsOn: ['^build'], inputs: ['default', '{workspaceRoot}/README.md'] }),
                'build--tsc': run({ inputs: ['default', '^production'], dependsOn: ['app:codegen'] }),
            },
        });
        const peer = project('peer', { targets: { build: aggregate('build'), 'build--tsc': run(), pack: aggregate('pack'), 'pack--pnpm': run() } });
        expect(reported(await checked(app, lib, peer), rows)).toStrictEqual(rows);
    });
});
