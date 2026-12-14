import targetsRule from '@rasm/conformance/targets/rule';
import { describe, expect, it } from 'vitest';
import { Conformance } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (target: Record<string, unknown> = {}) => ({ executor: 'nx:run-commands', options: { command: 'true' }, ...target });
const aggregate = (name: string) => ({ executor: 'nx:noop', inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }], dependsOn: [{ target: `${name}--*`, params: 'forward' as const }] });
const checked = Conformance.report(targetsRule, undefined);
const app = { targets: { codegen: aggregate('codegen'), 'codegen--cf': run(), clean: { executor: '@rasm/nx:clean', inputs: [] }, test: run(), build: run() } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('targets', () => {
    it('counts parsed shell commands and ignores separators in comments and here-documents', async () => {
        const file = 'libs/lib/package.json';
        const violations = await checked({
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
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'lib', file, message: 'nx.targets.background contains a multi-command shell string' },
            { sourceProject: 'lib', file, message: 'nx.targets.pipeline contains a multi-command shell string' },
        ]);
    });

    it('checks base options even when defaultConfiguration overrides them', async () => {
        const violations = await checked({
            projects: {
                cli: { targets: { deploy: { executor: 'nx:run-commands', options: { command: 'echo deploy', parallel: 'yes' }, defaultConfiguration: 'preview', configurations: { preview: { parallel: true } } } } },
            },
        });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.sourceProject).toBe('cli');
        expect(violations[0]?.message).toMatch(/^cli:deploy .*parallel/su);
    });

    it('rejects missing defaultConfiguration and projects-form dependsOn naming nonexistent targets', async () => {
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

    it('rejects typoed self and ^target dependsOn entries naming targets absent across the workspace while accepting existing workspace target hooks', async () => {
        const violations = await checked({
            projects: {
                app,
                lib: {
                    targets: {
                        test: run({
                            dependsOn: ['^biuld', 'comiple', 'missing--*', '^codegen', 'codegen', 'build', '^test', '^build'],
                        }),
                        build: run(),
                    },
                },
            },
        });

        expect(violations).toHaveLength(3);
        expect(violations.map(({ message }) => message)).toStrictEqual(['lib:test dependsOn "^biuld" names no target, name an existing one or drop it', 'lib:test dependsOn "comiple" names no target, name an existing one or drop it', 'lib:test dependsOn "missing--*" names no target, name an existing one or drop it']);
    });

    it('rejects continuous targets combined with cache: true or parallelism: false deadlocks', async () => {
        const violations = await checked({
            projects: {
                server: {
                    targets: {
                        serve: run({ continuous: true, cache: true }),
                        serialServe: run({ continuous: true, parallelism: false }),
                        liveServe: run({ continuous: true }),
                    },
                },
                client: {
                    targets: {
                        e2e: run({ parallelism: false, dependsOn: [{ projects: ['server'], target: 'liveServe' }] }),
                        watch: run({ dependsOn: [{ projects: ['server'], target: 'serialServe' }] }),
                    },
                },
            },
        });

        expect(violations).toHaveLength(3);
        expect(violations.map(({ sourceProject }) => sourceProject)).toStrictEqual(['server', 'client', 'server']);
        expect(violations[0]?.message).toContain('continuous: true and cache: true');
        expect(violations[1]?.message).toContain('parallelism: false while depending on continuous target server:liveServe');
        expect(violations[2]?.message).toContain('continuous with parallelism: false while depended on by client:watch');
    });

    it('rejects cached build targets missing outputs and cached pack targets with empty or missing outputs while accepting explicit empty build outputs', async () => {
        const violations = await checked({
            projects: {
                bad: {
                    targets: {
                        build: run({ cache: true }),
                        'pack--empty': run({ cache: true, outputs: [] }),
                        pack: run({ cache: true }),
                    },
                },
                good: {
                    targets: {
                        build: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/good'] }),
                        'build--rlib': run({ cache: true, outputs: [] }),
                        pack: run({ cache: true, options: { command: 'true', outputPath: '.artifacts/pack' } }),
                        'pack--yak': run({ cache: true, options: { command: 'true', outputs: ['.artifacts/yak/*.yak'] } }),
                        'build--agg': { executor: 'nx:noop', cache: true, inputs: [{ externalDependencies: [] }], dependsOn: ['build'] },
                    },
                },
            },
        });

        expect(violations).toHaveLength(3);
        expect(violations.every(({ sourceProject }) => sourceProject === 'bad')).toBe(true);
    });

    it('accepts collapsed targets, valid options, resolved dependsOn, executor-less grouping targets, and quoted shell separators', async () => {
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

    it('rejects cached release-publish targets and multi-command declared targets across package.json and project.json', async () => {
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

        expect(violations).toHaveLength(8);
        expect(violations.filter(({ message }) => message.includes('release publish'))).toHaveLength(3);
        expect(violations.filter(({ message }) => message.includes('multi-command'))).toHaveLength(5);
    });

    it('rejects unbounded clean/noop inputs, disconnected aggregates, and uncached checks, and autofixes declared inputs: []', async () => {
        const result = await Conformance.fix(
            targetsRule,
            undefined,
        )({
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
            files: {
                'libs/bad/package.json': {
                    name: '@test/bad',
                    nx: { targets: { clean: { executor: '@rasm/nx:clean' }, 'noop-nonempty': { executor: 'nx:noop', inputs: ['default'] } } },
                },
            },
        });

        expect(result.before).toHaveLength(5);

        const updated = result.read('libs/bad/package.json');

        expect(updated).toContain('"inputs": []');
    });
});
