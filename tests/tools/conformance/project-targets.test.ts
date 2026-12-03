import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { TargetConfiguration } from '@nx/devkit';
import rule from '@rasm/conformance/project-targets';
import { describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVALID_PARALLEL = `lib | lib:build:broken SchemaError({"message":"Property 'parallel' does not match the schema. 'yes' should be a 'boolean'."})`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Omit<TargetConfiguration, 'executor' | 'options'> = {}): TargetConfiguration => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });

const aggregate = (name: string, inputs?: TargetConfiguration['inputs']): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' }], ...(inputs === undefined ? {} : { inputs }) });

const checked = (...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { projects });

const app = project('app', { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: aggregate('clean'), 'clean--docker': run(), test: aggregate('test'), 'test--vitest': run() } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project targets', () => {
    it('accepts valid options, dependsOn entries Nx resolves, and targets depending on tool targets in place of the target forwarding to them', async () => {
        const lib = project('lib', {
            targets: {
                build: aggregate('build', ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts', transitive: true }]),
                'build--tsc': run({
                    inputs: ['default', { externalDependencies: ['typescript'] }, { dependentTasksOutputFiles: '**/*.d.ts' }],
                    dependsOn: ['^build--*', 'codegen--*', { projects: '*', target: 'clean--docker' }, 'app:codegen--cf', { projects: 'name:ap*', target: 'codegen--*', params: 'ignore', options: 'forward', inputs: false, waitFor: 'ready' }],
                    configurations: { watch: { command: 'tsc --watch' } },
                }),
                check: { executor: 'nx:noop', dependsOn: [{ target: 'check--*', params: 'forward', projects: ['lib'] }], inputs: ['default', '^default'] },
                'check--tsc': run({ dependsOn: ['build--tsc'] }),
            },
        });
        await expect(checked(app, lib)).resolves.toStrictEqual([]);
    });

    it('reports a project outside the project schema beside a valid project, and options outside their executor schema under each configuration', async () => {
        const rows = ['lib | lib data/targets/build/dependsOn/0 must be string', INVALID_PARALLEL, `lib | lib:missing Unable to resolve @rasm/absent:run.\nCannot find module '@rasm/absent/package.json'`];
        const lib = project('lib', { targets: { build: run({ dependsOn: [{ target: 'build', projects: ['app'], dependencies: true }], configurations: { broken: { parallel: 'yes' } } }), missing: { executor: '@rasm/absent:run' } } });
        expect(reported(await checked(lib, app), rows)).toStrictEqual(rows);
    });

    it('checks the effective default and every other named configuration', async () => {
        const lib = project('lib', {
            targets: {
                build: { executor: 'nx:run-script', defaultConfiguration: 'release', configurations: { release: { script: 'build' }, preview: {}, debug: { script: false } } },
            },
        });
        const rows = [`lib | lib:build:preview SchemaError({"message":"Required property 'script' is missing"})`, `lib | lib:build:debug SchemaError({"message":"Property 'script' does not match the schema. 'false' should be a 'string'."})`];
        expect(reported(await checked(lib), rows)).toStrictEqual(rows);
    });

    it('supplies the project and invocation directory to executor smart defaults', async () => {
        const lib = project('lib', { targets: { build: { executor: '@sample/runner:build' } } });
        const schema = {
            type: 'object',
            properties: {
                project: { type: 'string', enum: ['lib'], $default: { $source: 'projectName' } },
                directory: { type: 'string', minLength: 1, $default: { $source: 'workingDirectory' } },
            },
            required: ['project', 'directory'],
        };
        const files = {
            'node_modules/@sample/runner/package.json': JSON.stringify({ name: '@sample/runner', executors: './executors.json' }),
            'node_modules/@sample/runner/executors.json': JSON.stringify({ executors: { build: { implementation: './build.js', schema: './schema.json' } } }),
            'node_modules/@sample/runner/schema.json': JSON.stringify(schema),
        };
        await expect(violations(rule, undefined, { projects: [lib], files })).resolves.toStrictEqual([]);
    });

    it.each([
        { invalid: 'a scalar dependsOn', dependsOn: 'build', rows: ['lib | lib data/targets/build/dependsOn'] },
        { invalid: 'a null entry', dependsOn: [null, 'missing'], rows: ['lib | lib data/targets/build/dependsOn/0', 'lib | lib:build dependsOn "missing" names no target'] },
        { invalid: 'a null project name', dependsOn: [{ projects: ['app', null], target: 'codegen--cf' }], rows: ['lib | lib data/targets/build/dependsOn/0'] },
    ])('reports $invalid and still checks valid targets', async ({ dependsOn, rows }) => {
        const lib = project('lib', {
            targets: {
                build: Object.defineProperty(run({ configurations: { broken: { parallel: 'yes' } } }), 'dependsOn', { value: dependsOn, enumerable: true }),
                check: run({ dependsOn: ['absent'] }),
            },
        });
        const expected = [...rows, INVALID_PARALLEL, 'lib | lib:check dependsOn "absent" names no target'];
        expect(reported(await checked(lib, app), expected)).toStrictEqual(expected);
    });

    it('reports Nx rejecting legacy projects selectors and still checks their sibling selectors', async () => {
        const lib = project('lib', { targets: { build: run({ dependsOn: [{ projects: 'dependencies', target: 'build' }, 'absent'] }) } });
        const rows = ['lib | lib:build dependsOn {"projects":"dependencies","target":"build"} lib has a dependsOn entry using projects: \'dependencies\'', 'lib | lib:build dependsOn "absent" names no target'];
        expect(reported(await checked(lib, app), rows)).toStrictEqual(rows);
    });

    it('reports dependsOn entries naming a target their own project, their named projects, or the projects a pattern selects lack, and a pattern no target matches, beside exact ^ entries no project holds', async () => {
        const rows = [
            'lib | lib:test--vitest dependsOn "install--docker" names no target',
            'lib | lib:test--vitest dependsOn "missing--*" names no target',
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

    it('reports a target glob that matches no target on its selected project', async () => {
        const rows = ['lib | lib:check dependsOn {"projects":["app"],"target":"build--*"} names no target'];
        const lib = project('lib', { targets: { check: run({ dependsOn: [{ projects: ['app'], target: 'build--*' }] }), 'build--tsc': run() } });
        expect(reported(await checked(app, lib), rows)).toStrictEqual(rows);
    });
});
