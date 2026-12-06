import type { NxJsonConfiguration, ProjectFileMap, ProjectGraph } from '@nx/devkit';
import { it } from '@rasm/testing/nx';
import { Effect } from 'effect';
import { describe, expect } from 'vitest';
import { invalidation } from '#/invalidation';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLEAN_NX_JSON: NxJsonConfiguration = {
    namedInputs: {
        default: ['{projectRoot}/**/*', '!{projectRoot}/README.md'],
        production: ['default', '!{projectRoot}/**/*.test.ts'],
    },
};

const POLYGLOT_FILES: Readonly<Record<string, string>> = {
    'package.json': '{"name":"repo","private":true}',
    'libs/ts-core/src/core.ts': 'export const core = 1;\n',
    'libs/ts-core/README.md': '# ts-core\n',
    'apps/ts-leaf/src/index.ts': 'export const leaf = 2;\n',
    'tests/ts-leaf/leaf.test.ts': 'export const ok = true;\n',
    'libs/py-leaf/src/mod.py': 'VALUE = 1\n',
    'libs/rs-leaf/src/lib.rs': 'pub fn value() -> u32 { 1 }\n',
    'libs/cs-leaf/Lib.cs': 'public static class Lib {}\n',
    'libs/cpp-leaf/lib.cpp': 'int value() { return 1; }\n',
    'libs/swift-leaf/Lib.swift': 'public let value = 1\n',
};

const POLYGLOT_GRAPH: ProjectGraph = {
    nodes: {
        'ts-core': {
            name: 'ts-core',
            type: 'lib',
            data: {
                root: 'libs/ts-core',
                metadata: { technologies: ['typescript'] },
                targets: {
                    build: { executor: 'nx:noop', cache: true, inputs: ['production', '^production'] },
                    check: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] },
                },
            },
        },
        'ts-leaf': {
            name: 'ts-leaf',
            type: 'app',
            data: {
                root: 'apps/ts-leaf',
                metadata: { technologies: ['typescript'] },
                targets: {
                    build: { executor: 'nx:noop', cache: true, inputs: ['production', '^production'], dependsOn: ['^build'] },
                    check: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] },
                },
            },
        },
        'ts-leaf-test': {
            name: 'ts-leaf-test',
            type: 'lib',
            data: {
                root: 'tests/ts-leaf',
                metadata: { technologies: ['vitest'] },
                targets: {
                    test: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] },
                },
            },
        },
        'py-leaf': {
            name: 'py-leaf',
            type: 'lib',
            data: {
                root: 'libs/py-leaf',
                metadata: { technologies: ['python'] },
                targets: {
                    check: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                },
            },
        },
        'rs-leaf': {
            name: 'rs-leaf',
            type: 'lib',
            data: {
                root: 'libs/rs-leaf',
                metadata: { technologies: ['rust'] },
                targets: {
                    check: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                },
            },
        },
        'cs-leaf': {
            name: 'cs-leaf',
            type: 'lib',
            data: {
                root: 'libs/cs-leaf',
                metadata: { technologies: ['dotnet'] },
                targets: {
                    build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                },
            },
        },
        'cpp-leaf': {
            name: 'cpp-leaf',
            type: 'lib',
            data: {
                root: 'libs/cpp-leaf',
                metadata: { technologies: ['cpp'] },
                targets: {
                    build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                },
            },
        },
        'swift-leaf': {
            name: 'swift-leaf',
            type: 'lib',
            data: {
                root: 'libs/swift-leaf',
                metadata: { technologies: ['swift'] },
                targets: {
                    build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                },
            },
        },
    },
    dependencies: {
        'ts-core': [],
        'ts-leaf': [{ source: 'ts-leaf', target: 'ts-core', type: 'static' }],
        'ts-leaf-test': [{ source: 'ts-leaf-test', target: 'ts-leaf', type: 'static' }],
        'py-leaf': [],
        'rs-leaf': [],
        'cs-leaf': [],
        'cpp-leaf': [],
        'swift-leaf': [],
    },
};

const POLYGLOT_FILE_MAP: ProjectFileMap = {
    'ts-core': [
        { file: 'libs/ts-core/src/core.ts', hash: 'h1' },
        { file: 'libs/ts-core/README.md', hash: 'h2' },
    ],
    'ts-leaf': [{ file: 'apps/ts-leaf/src/index.ts', hash: 'h3' }],
    'ts-leaf-test': [{ file: 'tests/ts-leaf/leaf.test.ts', hash: 'h4' }],
    'py-leaf': [{ file: 'libs/py-leaf/src/mod.py', hash: 'h5' }],
    'rs-leaf': [{ file: 'libs/rs-leaf/src/lib.rs', hash: 'h6' }],
    'cs-leaf': [{ file: 'libs/cs-leaf/Lib.cs', hash: 'h7' }],
    'cpp-leaf': [{ file: 'libs/cpp-leaf/lib.cpp', hash: 'h8' }],
    'swift-leaf': [{ file: 'libs/swift-leaf/Lib.swift', hash: 'h9' }],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('invalidation.selectProbes', () => {
    it('derives leaf, shared-lib, test-file, and readme probes across every ecosystem with exact reverse-dependency closures', () => {
        const probes = invalidation.selectProbes(POLYGLOT_GRAPH, POLYGLOT_FILE_MAP);
        const byKey = new Map(probes.map((probe) => [`${probe.ecosystem}:${probe.kind}`, probe] as const));

        expect([...byKey.keys()].toSorted()).toStrictEqual(['cpp:leaf-source', 'docs:readme', 'dotnet:leaf-source', 'python:leaf-source', 'rust:leaf-source', 'swift:leaf-source', 'typescript:shared-lib', 'typescript:test-file']);
        expect(byKey.get('typescript:shared-lib')?.allowedProjects).toStrictEqual(['ts-core', 'ts-leaf', 'ts-leaf-test']);
        expect(byKey.get('docs:readme')?.allowedProjects).toStrictEqual([]);
    });

    it('does not misclassify a TypeScript project holding fixture Python files and selects only project-root README.md', () => {
        const graph: ProjectGraph = {
            nodes: {
                'ts-plugin': {
                    name: 'ts-plugin',
                    type: 'lib',
                    data: { root: 'libs/ts-plugin', metadata: { technologies: ['typescript'] }, targets: { check: { executor: 'nx:noop', cache: true } } },
                },
            },
            dependencies: { 'ts-plugin': [] },
        };
        const fileMap: ProjectFileMap = {
            'ts-plugin': [
                { file: 'libs/ts-plugin/src/index.ts', hash: 'h1' },
                { file: 'libs/ts-plugin/fixtures/sample.py', hash: 'h2' },
                { file: 'libs/ts-plugin/docs/README.md', hash: 'h3' },
            ],
        };

        const probes = invalidation.selectProbes(graph, fileMap);

        expect(probes.map(({ ecosystem, kind, file }) => [ecosystem, kind, file])).toStrictEqual([['typescript', 'leaf-source', 'libs/ts-plugin/src/index.ts']]);
    });
});

describe('invalidation.evaluateProbes', () => {
    it('reports zero false invalidations and zero readme impact on a clean polyglot workspace', async ({ workspace }) => {
        workspace.write(POLYGLOT_FILES);
        const probes = invalidation.selectProbes(POLYGLOT_GRAPH, POLYGLOT_FILE_MAP);

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: POLYGLOT_GRAPH, nxJson: CLEAN_NX_JSON, probes, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.totalFalseInvalidations).toBe(0);
        expect(summary.readmeAffectedTasks).toBe(0);
        expect(summary.minLeafCacheHitRatePct).toBeGreaterThanOrEqual(80);
    });

    it('detects readme invalidation regressions when default inputs drop the README exclusion', async ({ workspace }) => {
        workspace.write(POLYGLOT_FILES);
        const leakyNxJson: NxJsonConfiguration = { namedInputs: { ...CLEAN_NX_JSON.namedInputs, default: ['{projectRoot}/**/*'] } };
        const probes = invalidation.selectProbes(POLYGLOT_GRAPH, POLYGLOT_FILE_MAP).filter(({ kind }) => kind === 'readme');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: POLYGLOT_GRAPH, nxJson: leakyNxJson, probes, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.readmeAffectedTasks).toBeGreaterThan(0);
        expect(summary.totalFalseInvalidations).toBeGreaterThan(0);
        expect(summary.results[0]?.falseInvalidations.some(({ project }) => project === 'ts-core')).toBe(true);
    });

    it('detects cross-ecosystem false invalidations when a target hashes a leaky workspace glob', async ({ workspace }) => {
        workspace.write(POLYGLOT_FILES);
        const leakyGraph: ProjectGraph = {
            ...POLYGLOT_GRAPH,
            nodes: {
                ...POLYGLOT_GRAPH.nodes,
                'py-leaf': {
                    name: 'py-leaf',
                    type: 'lib',
                    data: {
                        root: 'libs/py-leaf',
                        metadata: { technologies: ['python'] },
                        targets: {
                            check: { executor: 'nx:noop', cache: true, inputs: ['default', '{workspaceRoot}/libs/rs-leaf/**/*'] },
                        },
                    },
                },
            },
        };
        const rustProbe = invalidation.selectProbes(leakyGraph, POLYGLOT_FILE_MAP).filter(({ ecosystem }) => ecosystem === 'rust');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: leakyGraph, nxJson: CLEAN_NX_JSON, probes: rustProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.totalFalseInvalidations).toBe(1);
        expect(summary.results[0]?.falseInvalidations[0]?.taskId).toBe('py-leaf:check');
    });

    it('detects build invalidation when a test file leaks into another projects build inputs', async ({ workspace }) => {
        workspace.write(POLYGLOT_FILES);
        const leakyGraph: ProjectGraph = {
            ...POLYGLOT_GRAPH,
            nodes: {
                ...POLYGLOT_GRAPH.nodes,
                'ts-leaf': {
                    name: 'ts-leaf',
                    type: 'app',
                    data: {
                        root: 'apps/ts-leaf',
                        metadata: { technologies: ['typescript'] },
                        targets: {
                            build: { executor: 'nx:noop', cache: true, inputs: ['production', '{workspaceRoot}/tests/ts-leaf/**/*'] },
                            check: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] },
                        },
                    },
                },
            },
        };
        const testProbe = invalidation.selectProbes(leakyGraph, POLYGLOT_FILE_MAP).filter(({ kind }) => kind === 'test-file');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: leakyGraph, nxJson: CLEAN_NX_JSON, probes: testProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.totalFalseInvalidations).toBe(1);
        expect(summary.results[0]?.falseInvalidations[0]?.taskId).toBe('ts-leaf:build');
    });

    it('detects colocated test-file invalidating its own build when production namedInput is configured', async ({ workspace }) => {
        workspace.write({ ...POLYGLOT_FILES, 'libs/colocated/src/app.ts': 'export const app = 1;\n', 'libs/colocated/src/app.test.ts': 'export const tested = 1;\n' });
        const colocatedGraph: ProjectGraph = {
            nodes: {
                colocated: {
                    name: 'colocated',
                    type: 'lib',
                    data: {
                        root: 'libs/colocated',
                        metadata: { technologies: ['typescript'] },
                        targets: {
                            build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                            test: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                        },
                    },
                },
            },
            dependencies: { colocated: [] },
        };
        const fileMap: ProjectFileMap = {
            colocated: [
                { file: 'libs/colocated/src/app.ts', hash: 'h1' },
                { file: 'libs/colocated/src/app.test.ts', hash: 'h2' },
            ],
        };
        const testProbe = invalidation.selectProbes(colocatedGraph, fileMap).filter(({ kind }) => kind === 'test-file');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: colocatedGraph, nxJson: CLEAN_NX_JSON, probes: testProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.totalFalseInvalidations).toBe(1);
        expect(summary.results[0]?.falseInvalidations[0]?.taskId).toBe('colocated:build');
    });

    it('does not falsely flag build on a dedicated test project whose test file is not excluded by production namedInputs', async ({ workspace }) => {
        workspace.write({ ...POLYGLOT_FILES, 'tests/dotnet/Rasm.Core.Tests/FooTests.cs': 'public class FooTests {}\n' });
        const dotnetTestGraph: ProjectGraph = {
            nodes: {
                'Rasm.Core.Tests': {
                    name: 'Rasm.Core.Tests',
                    type: 'lib',
                    data: {
                        root: 'tests/dotnet/Rasm.Core.Tests',
                        metadata: { technologies: ['dotnet'] },
                        targets: {
                            build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                            test: { executor: 'nx:noop', cache: true, inputs: ['default'], dependsOn: ['build'] },
                        },
                    },
                },
            },
            dependencies: { 'Rasm.Core.Tests': [] },
        };
        const fileMap: ProjectFileMap = {
            'Rasm.Core.Tests': [{ file: 'tests/dotnet/Rasm.Core.Tests/FooTests.cs', hash: 'h1' }],
        };
        const testProbe = invalidation.selectProbes(dotnetTestGraph, fileMap).filter(({ kind }) => kind === 'test-file');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: dotnetTestGraph, nxJson: CLEAN_NX_JSON, probes: testProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(testProbe).toHaveLength(1);
        expect(summary.totalFalseInvalidations).toBe(0);
    });

    it('does not falsely flag build on a dedicated compiled test project whose test target depends on a default-input build', async ({ workspace }) => {
        workspace.write({ ...POLYGLOT_FILES, 'tests/cpp/runtime/pool.test.cpp': 'int main() { return 0; }\n' });
        const cppNxJson: NxJsonConfiguration = {
            namedInputs: {
                default: ['{projectRoot}/**/*', '!{projectRoot}/README.md'],
                production: ['default', '!{projectRoot}/**/*.{spec,test,bench,media}.*'],
            },
        };
        const cppTestGraph: ProjectGraph = {
            nodes: {
                'cpp-runtime-tests': {
                    name: 'cpp-runtime-tests',
                    type: 'lib',
                    data: {
                        root: 'tests/cpp/runtime',
                        metadata: { technologies: ['cpp'] },
                        targets: {
                            build: { executor: 'nx:noop', cache: true, inputs: ['default'] },
                            test: { executor: 'nx:noop', cache: true, inputs: ['default'], dependsOn: ['build'] },
                        },
                    },
                },
            },
            dependencies: { 'cpp-runtime-tests': [] },
        };
        const fileMap: ProjectFileMap = {
            'cpp-runtime-tests': [{ file: 'tests/cpp/runtime/pool.test.cpp', hash: 'h1' }],
        };
        const testProbe = invalidation.selectProbes(cppTestGraph, fileMap).filter(({ kind }) => kind === 'test-file');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: cppTestGraph, nxJson: cppNxJson, probes: testProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(testProbe).toHaveLength(1);
        expect(summary.totalFalseInvalidations).toBe(0);
    });

    it('recognizes explicit target-level project inputs and their dependency closure while still flagging raw cross-project globs', async ({ workspace }) => {
        workspace.write({
            ...POLYGLOT_FILES,
            'libs/py-records/records.py': 'RECORD = 1\n',
            'libs/py-refurb/plugin.py': 'PLUGIN = 1\n',
            'libs/py-stubs/stubs.py': 'STUB = 1\n',
            'libs/py-consumer/app.py': 'APP = 1\n',
            'libs/py-leaky/leaky.py': 'LEAKY = 1\n',
        });
        const pyGraph: ProjectGraph = {
            nodes: {
                'py-records': {
                    name: 'py-records',
                    type: 'lib',
                    data: { root: 'libs/py-records', metadata: { technologies: ['python'] }, targets: { check: { executor: 'nx:noop', cache: true, inputs: ['default'] } } },
                },
                'py-refurb': {
                    name: 'py-refurb',
                    type: 'lib',
                    data: { root: 'libs/py-refurb', metadata: { technologies: ['python'] }, targets: { check: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] } } },
                },
                'py-stubs': {
                    name: 'py-stubs',
                    type: 'lib',
                    data: { root: 'libs/py-stubs', metadata: { technologies: ['python'] }, targets: { check: { executor: 'nx:noop', cache: true, inputs: ['default'] } } },
                },
                'py-consumer': {
                    name: 'py-consumer',
                    type: 'lib',
                    data: {
                        root: 'libs/py-consumer',
                        metadata: { technologies: ['python'] },
                        targets: {
                            check: {
                                executor: 'nx:noop',
                                cache: true,
                                inputs: ['default', { input: 'production', projects: ['py-stubs'] }, { input: 'production', projects: ['py-refurb'] }, { input: 'production', projects: ['py-refurb'], dependencies: true }],
                            },
                        },
                    },
                },
                'py-leaky': {
                    name: 'py-leaky',
                    type: 'lib',
                    data: {
                        root: 'libs/py-leaky',
                        metadata: { technologies: ['python'] },
                        targets: {
                            check: {
                                executor: 'nx:noop',
                                cache: true,
                                inputs: ['default', { input: 'production', projects: ['py-stubs'] }, '{workspaceRoot}/libs/py-stubs/**/*.py'],
                            },
                        },
                    },
                },
            },
            dependencies: {
                'py-records': [],
                'py-refurb': [{ source: 'py-refurb', target: 'py-records', type: 'static' }],
                'py-stubs': [],
                'py-consumer': [],
                'py-leaky': [],
            },
        };
        const probes = [
            { ecosystem: 'python' as const, kind: 'leaf-source' as const, project: 'py-stubs', file: 'libs/py-stubs/stubs.py', allowedProjects: ['py-stubs'] },
            { ecosystem: 'python' as const, kind: 'shared-lib' as const, project: 'py-records', file: 'libs/py-records/records.py', allowedProjects: ['py-records', 'py-refurb'] },
        ];

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: pyGraph, nxJson: CLEAN_NX_JSON, probes, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.results[0]?.falseInvalidations.map(({ taskId }) => taskId)).toStrictEqual(['py-leaky:check']);
        expect(summary.results[1]?.falseInvalidations).toStrictEqual([]);
    });

    it('still flags catch-all wildcard project selectors in target inputs as false invalidations', async ({ workspace }) => {
        workspace.write(POLYGLOT_FILES);
        const wildcardGraph: ProjectGraph = {
            ...POLYGLOT_GRAPH,
            nodes: {
                ...POLYGLOT_GRAPH.nodes,
                'py-leaf': {
                    name: 'py-leaf',
                    type: 'lib',
                    data: {
                        root: 'libs/py-leaf',
                        metadata: { technologies: ['python'] },
                        targets: {
                            check: { executor: 'nx:noop', cache: true, inputs: ['default', { input: 'production', projects: ['*'] }] },
                        },
                    },
                },
            },
        };
        const rustProbe = invalidation.selectProbes(wildcardGraph, POLYGLOT_FILE_MAP).filter(({ ecosystem }) => ecosystem === 'rust');

        const summary = await Effect.runPromise(invalidation.evaluateProbes({ projectGraph: wildcardGraph, nxJson: CLEAN_NX_JSON, probes: rustProbe, targets: invalidation.DEFAULT_TARGETS }));

        expect(summary.totalFalseInvalidations).toBe(1);
        expect(summary.results[0]?.falseInvalidations[0]?.taskId).toBe('py-leaf:check');
    });
});
