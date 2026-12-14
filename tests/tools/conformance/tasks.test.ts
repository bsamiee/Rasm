import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import tasksRule from '@rasm/conformance/tasks/rule';
import { Array, Order, Predicate } from 'effect';
import { describe, expect, it, vi } from 'vitest';
import { Conformance } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IGNORED = { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': 'generated/\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = ({ options, ...target }: Record<string, unknown> = {}) => ({ executor: 'nx:run-commands', ...target, options: { command: 'true', ...(Predicate.isReadonlyObject(options) && options) } });
const cleaned = (targets: Record<string, ReturnType<typeof run>>) => ({ clean: { executor: '@rasm/nx:clean' }, ...targets });
const tool = (data: Record<string, unknown> = {}) => ({ metadata: { js: { packageName: '@rasm/tool' } }, projectFiles: ['executor.ts'], ...data });
const aggregate = (name: string) => ({ executor: 'nx:noop', dependsOn: [{ target: `${name}--*`, params: 'forward' as const }] });
const owned = (inputs: unknown[]) => ({ ...run({ cache: true, inputs, outputs: ['{workspaceRoot}/.artifacts/tool/{projectName}'] }), executor: '@rasm/tool:run' });

const checked = Conformance.report(tasksRule, undefined);
const checkedOnDisk = Conformance.onDisk(tasksRule, undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tasks', () => {
    it('treats an exclusion-only output list as a workspace-wide write', async () => {
        const violations = await checked({
            files: IGNORED,
            projects: { lib: { targets: { bundle: run({ cache: true, outputs: ['!{workspaceRoot}/.artifacts/**'] }) } } },
        });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.sourceProject).toBe('lib');
        expect(violations[0]?.message).toContain('lib:bundle writes .');
    });

    it('rejects gitignored files hashed from a nondefault configuration output', async () => {
        const violations = await checkedOnDisk({
            files: { ...IGNORED, 'libs/lib/dist/stale.js': '' },
            projects: {
                lib: {
                    targets: {
                        bundle: run({
                            cache: true,
                            inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }],
                            outputs: ['{projectRoot}/{options.out}'],
                            options: { out: '.artifacts/base' },
                            configurations: { release: { out: 'dist' } },
                        }),
                    },
                    projectFiles: ['entry.ts'],
                },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'lib', message: 'lib:bundle:release hashes libs/lib/dist/stale.js inside its own output libs/lib/dist, exclude outputs from its inputs' }]);
    });

    it('accepts ignored cached outputs, sibling prefixes, workspace executor inputs, and machine paths on unhashed projects', async () => {
        vi.stubEnv('RASM_CONFORMANCE_MODE', 'ci');
        const lib = {
            targets: cleaned({
                build: run({
                    cache: true,
                    inputs: ['{projectRoot}/**/*', '{projectRoot}/../shared/**', { env: 'RASM_CONFORMANCE_MODE' }],
                    outputs: ['{workspaceRoot}/.artifacts/tsc/{projectName}'],
                    options: { cwd: '{projectRoot}', scratch: `.cache${tmpdir()}` },
                    configurations: { release: { command: 'echo 2001-01-01T00:00:00Z' } },
                }),
                check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib-types'] }),
                pack: run({ cache: true, outputs: ['{projectRoot}/{options.out}'], options: { out: 'dist' }, configurations: { preview: { out: 'dist/preview' } }, dependsOn: ['build'] }),
                codegen: owned(['default', { input: 'default', projects: ['tool'] }]),
                serve: run({ inputs: [`${homedir()}/serve.js`] }),
            }),
            projectFiles: ['entry.ts'],
        };

        await expect(checked({ files: IGNORED, projects: { lib, host: { targets: { install: run({ outputs: ['{projectRoot}/dist'], options: { command: `cp -R dist ${homedir()}/Applications` } }), clean: run() } }, tool: tool() } })).resolves.toStrictEqual([]);
    });

    it('detects .nxignore re-including a gitignored output folder', async () => {
        const violations = await checked({
            files: { '.gitignore': '.artifacts/\ndist/\n', '.nxignore': '!dist/\n' },
            projects: { lib: { targets: { build: run({ cache: true, outputs: ['{projectRoot}/dist'] }) } } },
        });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.sourceProject).toBe('lib');
        expect(violations[0]?.message).toContain('.gitignore ignores but .nxignore re-includes');
    });

    it('deduplicates identical multi-configuration output folders and overlapping writers', async () => {
        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: {
                    targets: cleaned({
                        build: run({ cache: true, outputs: ['{workspaceRoot}/../../escaped', '{workspaceRoot}/.artifacts/tsc/lib'], configurations: { release: { command: 'true' }, preview: { command: 'true' } } }),
                        pack: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/sub'], configurations: { release: { command: 'true' } } }),
                    }),
                },
            },
        });

        expect(violations).toHaveLength(2);
        expect(violations.some(({ message }) => message.includes('lib:build writes ../escaped outside the workspace'))).toBe(true);
        expect(violations.some(({ message }) => message.includes('lib:build writes .artifacts/tsc/lib, which holds .artifacts/tsc/lib/sub of lib:pack'))).toBe(true);
    });

    it('deduplicates self-output contamination caught by both inspected files and declared selfInputs', async () => {
        const violations = await checkedOnDisk({
            files: { ...IGNORED, 'libs/lib/dist/stale.js': '' },
            projects: {
                lib: {
                    targets: {
                        self: run({ cache: true, inputs: ['{projectRoot}/**/*', '{workspaceRoot}/.artifacts/tsc/self/**/*'], outputs: ['{workspaceRoot}/.artifacts/tsc/self'] }),
                        'ignored-self': run({ cache: true, inputs: [{ fileset: '{projectRoot}/**/*', includeIgnored: true }], outputs: ['{projectRoot}/dist'] }),
                    },
                    projectFiles: ['entry.ts'],
                },
            },
        });

        expect(violations).toHaveLength(2);
        expect(violations.some(({ message }) => message.includes('lib:self hashes .artifacts/tsc/self/**/* inside its own output'))).toBe(true);
        expect(violations.some(({ message }) => message.includes('lib:ignored-self hashes libs/lib/dist/stale.js inside its own output'))).toBe(true);
    });

    it('reports cached clean tasks and cached tasks depending on clean', async () => {
        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: { targets: cleaned({ build: run({ cache: true, outputs: [], dependsOn: ['clean'] }) }) },
                cache: { targets: { clean: { executor: '@rasm/nx:clean', cache: true } } },
            },
        });

        expect(violations.flatMap(({ sourceProject }) => Array.fromNullishOr(sourceProject)).toSorted(Order.String)).toStrictEqual(['cache', 'lib']);
    });

    it('reports unsafe output folders, outside-workspace paths, Windows paths, and glob overlaps', async () => {
        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: {
                    targets: cleaned({
                        build: run({
                            cache: true,
                            inputs: [String.raw`{workspaceRoot}/D:\external\**`, String.raw`{workspaceRoot}/\\server\share\**`],
                            outputs: ['{projectRoot}/{options.out}'],
                            options: { out: 'dist', cwd: '{workspaceRoot}/../outside' },
                            configurations: { inplace: { out: 'src' }, windows: { cwd: String.raw`C:\temp` } },
                        }),
                        check: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib'] }),
                        pack: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/tsc/lib/packed'] }),
                        codegen: run({ cache: true, outputs: ['{projectRoot}/generated'] }),
                        emit: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib?/types'] }),
                        types: run({ cache: true, outputs: ['{workspaceRoot}/.artifacts/emit/lib1/types'] }),
                        absolute: run({ cache: true, options: { outputPath: '/*/external' } }),
                    }),
                    projectFiles: ['entry.ts'],
                },
            },
        });

        expect(violations).toHaveLength(10);
        expect(violations.some(({ message }) => message.includes('libs/lib/generated'))).toBe(true);
        expect(violations.some(({ message }) => message.includes(String.raw`D:\external`))).toBe(true);
        expect(violations.some(({ message }) => message.includes(String.raw`C:\temp`))).toBe(true);
    });

    it('reports tasks depending on parameter-forwarding aggregates', async () => {
        const violations = await checked({
            files: IGNORED,
            projects: {
                app: { targets: { codegen: aggregate('codegen'), 'codegen--cf': run() } },
                leaf: { targets: { check: run() } },
                peer: { targets: { build: aggregate('build'), 'build--tsc': run() } },
                bridge: { targets: { check: run() }, depsItCreates: ['peer'] },
                shield: { targets: { build: run() }, depsItCreates: ['peer'] },
                lib: { targets: { build: run({ dependsOn: ['^build'] }), check: run({ dependsOn: ['app:codegen', 'leaf:check'] }) }, depsItCreates: ['peer'] },
                indirect: { targets: { build: run({ dependsOn: ['^build'] }) }, depsItCreates: ['bridge'] },
                shielded: { targets: { build: run({ dependsOn: ['^build'] }) }, depsItCreates: ['shield'] },
            },
        });

        expect(violations.flatMap(({ sourceProject }) => Array.fromNullishOr(sourceProject)).toSorted(Order.String)).toStrictEqual(['indirect', 'lib', 'lib']);
    });

    it('reports missing workspace executor inputs and machine-local paths in hashed projects and env values', async () => {
        vi.stubEnv('RASM_CONFORMANCE_TOOL', `node ${homedir()}/bin/tool`);
        vi.stubEnv('RASM_CONFORMANCE_PREFIX', '/opt/rasm');
        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: {
                    targets: cleaned({
                        build: run({
                            cache: true,
                            inputs: ['{workspaceRoot}/../shared/**', { input: 'default', projects: ['tool'] }, { runtime: `${homedir()}/bin/tsc --version` }, { env: 'RASM_CONFORMANCE_TOOL' }, { env: 'RASM_CONFORMANCE_PREFIX' }],
                            outputs: ['{workspaceRoot}/.artifacts/tsc/lib'],
                            options: { cwd: tmpdir(), scratch: realpathSync(tmpdir()) },
                        }),
                        codegen: owned(['default']),
                    }),
                },
                tool: tool({ namedInputs: { scratch: [`${tmpdir()}/**`] } }),
            },
        });

        expect(violations.some(({ message }) => message.includes('runs an executor of tool'))).toBe(true);
        expect(violations.some(({ message }) => message.includes('RASM_CONFORMANCE_TOOL='))).toBe(true);
        expect(violations.some(({ message }) => message.includes('RASM_CONFORMANCE_PREFIX='))).toBe(true);
        expect(violations.some(({ sourceProject }) => sourceProject === 'tool')).toBe(true);
    });

    it('rejects expanded machine-local environment variables and runtime commands', async () => {
        vi.stubEnv('HOME', undefined);
        vi.stubEnv('GITHUB_RUN_ID', undefined);
        const violations = await checked({
            files: IGNORED,
            projects: {
                lib: {
                    targets: {
                        check: run({
                            cache: true,
                            inputs: [
                                { env: 'HOME' },
                                { env: 'GITHUB_RUN_ID' },
                                { env: 'ZELLIJ_SESSION_NAME' },
                                { env: 'RUNNER_TEMP' },
                                { runtime: 'sw_vers -buildVersion' },
                                { runtime: '/nix/store/xyz-tool/bin/tool --version' },
                                { runtime: 'hostname' },
                                { runtime: 'whoami' },
                                { runtime: 'id -un' },
                                { runtime: 'uname -n' },
                                { runtime: '/opt/homebrew/bin/tool --version' },
                                { runtime: '/Users/alice/tool --version' },
                                { runtime: 'uname -sm' },
                                { runtime: 'node --version' },
                            ],
                        }),
                    },
                },
            },
        });

        expect(violations).toHaveLength(12);
        expect(violations.filter(({ message }) => message.includes('machine-local environment variable'))).toHaveLength(4);
        expect(violations.filter(({ message }) => message.includes('machine-specific runtime input'))).toHaveLength(8);
    });
});
