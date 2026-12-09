import { posix } from 'node:path';
import type { NxJsonConfiguration, ProjectGraph, TargetConfiguration } from '@nx/devkit';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Predicate, Record, Struct } from 'effect';
import { expect } from 'vitest';
import { Probe } from '#/probe';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX_JSON: NxJsonConfiguration = { namedInputs: { default: ['{projectRoot}/**/*', '!{projectRoot}/README.md'], production: ['default', '!{projectRoot}/**/*.{test,bench}.ts'] } };

const POLYGLOT = {
    'ts-core': { root: 'libs/ts-core', technology: 'typescript', files: ['src/core.ts', 'README.md'], targets: { build: { inputs: ['production', '^production'] }, check: { inputs: ['default', '^production'] } } },
    'ts-leaf': { root: 'apps/ts-leaf', technology: 'typescript', files: ['src/index.ts'], uses: ['ts-core'], targets: { build: { inputs: ['production', '^production'], dependsOn: ['^build'] }, check: { inputs: ['default', '^production'] } } },
    'ts-leaf-test': { root: 'tests/ts-leaf', technology: 'vitest', files: ['leaf.test.ts'], uses: ['ts-leaf'], targets: { test: { inputs: ['default', '^production'] } } },
    'py-leaf': { root: 'libs/py-leaf', technology: 'python', files: ['src/mod.py'], targets: { check: { inputs: ['default'] } } },
    'rs-leaf': { root: 'libs/rs-leaf', technology: 'rust', files: ['src/lib.rs'], targets: { check: { inputs: ['default'] } } },
    'cs-leaf': { root: 'libs/cs-leaf', technology: 'dotnet', files: ['Lib.cs'], targets: { build: { inputs: ['default'] } } },
    'cpp-leaf': { root: 'libs/cpp-leaf', technology: 'cpp', files: ['lib.cpp'], targets: { build: { inputs: ['default'] } } },
    'swift-leaf': { root: 'libs/swift-leaf', technology: 'swift', files: ['Lib.swift'], targets: { build: { inputs: ['default'] } } },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = (projects: Record.ReadonlyRecord<string, { readonly root: string; readonly technology: string; readonly files: readonly string[]; readonly targets: Record.ReadonlyRecord<string, Pick<TargetConfiguration, 'inputs' | 'dependsOn' | 'outputs'>>; readonly uses?: readonly string[] }>) => {
    const held = Record.map(projects, ({ root, files }) => files.map((file) => ({ file: posix.join(root, file), hash: file })));
    const graph: ProjectGraph = {
        nodes: Record.map(projects, ({ root, technology, targets }, name) => ({ name, type: 'lib', data: { root, metadata: { technologies: [technology] }, targets: Record.map(targets, (target) => ({ executor: 'nx:noop', cache: true, ...target })) } })),
        dependencies: Record.map(projects, ({ uses = [] }, source) => uses.map((target) => ({ source, target, type: 'static' }))),
    };
    return { graph, files: held, written: { 'package.json': '{"name":"repo","private":true}', ...Record.fromIterableWith(Record.values(held).flat(), ({ file }) => [file, '']) } };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('selects leaf, test-file, shared-lib, TS suite/color, and readme probes per ecosystem with exact reverse-dependency closures', () => {
    const { graph, files } = fixture({
        ...POLYGLOT,
        'ts-leaf-bench': { root: 'tests/ts-bench', technology: 'vitest', files: ['leaf.bench.ts'], uses: ['ts-leaf'], targets: { bench: { inputs: ['default'] } } },
        '@rasm/color': { root: 'libs/typescript/graphics/color', technology: 'typescript', files: ['color.ts'], targets: { build: { inputs: ['production'] } } },
        '@rasm/theme': { root: 'libs/theme', technology: 'typescript', files: ['theme.ts'], uses: ['@rasm/color'], targets: { check: { inputs: ['default', '^production'] } } },
    });

    expect(Probe.select(graph, files)).toMatchObject([
        { _tag: 'LeafSource', ecosystem: 'typescript', project: '@rasm/theme' },
        { _tag: 'TestFile', ecosystem: 'typescript', project: 'ts-leaf-test', allowedProjects: ['ts-leaf-test'] },
        { _tag: 'SharedLib', ecosystem: 'typescript', project: 'ts-core', allowedProjects: ['ts-core', 'ts-leaf', 'ts-leaf-bench', 'ts-leaf-test'] },
        { _tag: 'LeafSource', ecosystem: 'python', project: 'py-leaf' },
        { _tag: 'LeafSource', ecosystem: 'rust', project: 'rs-leaf' },
        { _tag: 'LeafSource', ecosystem: 'dotnet', project: 'cs-leaf' },
        { _tag: 'LeafSource', ecosystem: 'cpp', project: 'cpp-leaf' },
        { _tag: 'LeafSource', ecosystem: 'swift', project: 'swift-leaf' },
        { _tag: 'BenchOnlyEdit', ecosystem: 'typescript', project: 'ts-leaf-bench', file: 'tests/ts-bench/leaf.bench.ts', allowedProjects: ['ts-leaf-bench'] },
        { _tag: 'TestOnlyEdit', ecosystem: 'typescript', project: 'ts-leaf-test', file: 'tests/ts-leaf/leaf.test.ts', allowedProjects: ['ts-leaf-test'] },
        { _tag: 'SharedColorProbe', ecosystem: 'typescript', project: '@rasm/color', file: 'libs/typescript/graphics/color/color.ts', allowedProjects: ['@rasm/color', '@rasm/theme'] },
        { _tag: 'Readme', project: 'ts-core', file: 'libs/ts-core/README.md' },
    ]);
});

it('classifies a TypeScript project holding Python fixtures as TypeScript, ignores excluded leaf paths, and excludes tests from SharedLib', () => {
    const { graph, files } = fixture({
        'ts-plugin': { root: 'libs/ts-plugin', technology: 'typescript', files: ['src/index.ts', 'fixtures/sample.py', 'src/index.fuzz.ts', 'vite.config.ts', 'docs/README.md'], targets: { check: {} } },
        'tests-support': { root: 'tests/support/shared', technology: 'typescript', files: ['helper.ts'], targets: { check: {} } },
        'tests-consumer': { root: 'tests/app', technology: 'vitest', files: ['app.test.ts'], uses: ['tests-support'], targets: { test: {} } },
    });

    expect(Probe.select(graph, files)).toStrictEqual([
        { _tag: 'LeafSource', ecosystem: 'typescript', project: 'ts-plugin', file: 'libs/ts-plugin/src/index.ts', allowedProjects: ['ts-plugin'] },
        { _tag: 'TestFile', ecosystem: 'typescript', project: 'tests-consumer', file: 'tests/app/app.test.ts', allowedProjects: ['tests-consumer'] },
        { _tag: 'TestOnlyEdit', ecosystem: 'typescript', project: 'tests-consumer', file: 'tests/app/app.test.ts', allowedProjects: ['tests-consumer'] },
    ]);
});

it('reports no false invalidation and no readme impact on a clean polyglot workspace', async ({ workspace }) => {
    const { graph, files, written } = fixture(POLYGLOT);
    workspace.write(written);

    const summary = await Effect.runPromise(Probe.evaluate(graph, NX_JSON, Probe.select(graph, files)));

    expect([summary.totalFalseInvalidations, summary.readmeAffectedTasks, summary.minLeafCacheHitRatePct >= 80]).toStrictEqual([0, 0, true]);
});

it('flags readme invalidations once default inputs drop the README exclusion', async ({ workspace }) => {
    const { graph, files, written } = fixture(POLYGLOT);
    workspace.write(written);

    const summary = await Effect.runPromise(Probe.evaluate(graph, { namedInputs: { ...NX_JSON.namedInputs, default: ['{projectRoot}/**/*'] } }, Probe.select(graph, files).filter(Predicate.isTagged('Readme'))));

    expect([summary.readmeAffectedTasks > 0, summary.totalFalseInvalidations > 0, summary.results[0]?.falseInvalidations.some(({ project }) => project === 'ts-core')]).toStrictEqual([true, true, true]);
});

it('accounts for explicit target project inputs and their dependency closure while flagging raw cross-project globs', async ({ workspace }) => {
    const { graph, written } = fixture({
        'py-records': { root: 'libs/py-records', technology: 'python', files: ['records.py'], targets: { check: { inputs: ['default'] } } },
        'py-refurb': { root: 'libs/py-refurb', technology: 'python', files: ['plugin.py'], uses: ['py-records'], targets: { check: { inputs: ['default', '^production'] } } },
        'py-stubs': { root: 'libs/py-stubs', technology: 'python', files: ['stubs.py'], targets: { check: { inputs: ['default'] } } },
        'py-consumer': { root: 'libs/py-consumer', technology: 'python', files: ['app.py'], targets: { check: { inputs: ['default', { input: 'production', projects: ['py-stubs'] }, { input: 'production', projects: ['py-refurb'] }, { input: 'production', projects: ['py-refurb'], dependencies: true }] } } },
        'py-leaky': { root: 'libs/py-leaky', technology: 'python', files: ['leaky.py'], targets: { check: { inputs: ['default', { input: 'production', projects: ['py-stubs'] }, '{workspaceRoot}/libs/py-stubs/**/*.py'] } } },
    });
    workspace.write(written);

    const summary = await Effect.runPromise(
        Probe.evaluate(graph, NX_JSON, [
            { _tag: 'LeafSource', ecosystem: 'python', project: 'py-stubs', file: 'libs/py-stubs/stubs.py', allowedProjects: ['py-stubs'] },
            { _tag: 'SharedLib', ecosystem: 'python', project: 'py-records', file: 'libs/py-records/records.py', allowedProjects: ['py-records', 'py-refurb'] },
        ]),
    );

    expect(summary.results.map(({ falseInvalidations }) => falseInvalidations.map(Struct.get('taskId')))).toStrictEqual([['py-leaky:check'], []]);
});

it('accounts for exact glob-free filesets and recursive upstream producers while flagging wildcard filesets', async ({ workspace }) => {
    const { graph, written } = fixture({
        'ts-shared': { root: 'libs/ts-shared', technology: 'typescript', files: ['shared.ts'], targets: { build: { inputs: ['production'] } } },
        'swift-app': {
            root: 'apps/swift-app',
            technology: 'swift',
            files: ['App.swift'],
            targets: {
                codegen: { inputs: ['default', '{workspaceRoot}/libs/ts-shared/shared.ts'], outputs: ['{projectRoot}/Generated.swift'] },
                build: { inputs: ['default', { dependentTasksOutputFiles: '**/*' }], dependsOn: ['codegen'] },
                'build--wildcard': { inputs: ['default', '{workspaceRoot}/libs/ts-shared/**/*.ts'], outputs: ['{projectRoot}/Wildcard.swift'] },
                'check--downstream-wildcard': { inputs: ['default', { dependentTasksOutputFiles: '**/*' }], dependsOn: ['build--wildcard'] },
            },
        },
    });
    workspace.write(written);

    const summary = await Effect.runPromise(Probe.evaluate(graph, NX_JSON, [{ _tag: 'SharedLib', ecosystem: 'typescript', project: 'ts-shared', file: 'libs/ts-shared/shared.ts', allowedProjects: ['ts-shared'] }]));

    expect(summary.results[0]?.falseInvalidations.map(Struct.get('taskId')).toSorted()).toStrictEqual(['swift-app:build--wildcard', 'swift-app:check--downstream-wildcard']);
});

it('evaluates split targets dynamically and exempts root check--* only for non-Readme probes', async ({ workspace }) => {
    const { graph, written } = fixture({
        rasm: { root: '.', technology: 'typescript', files: ['package.json', 'README.md'], targets: { 'check--typescript': { inputs: ['{workspaceRoot}/**/*.ts', '{workspaceRoot}/**/*.md'] } } },
        'ts-lib': { root: 'libs/ts-lib', technology: 'typescript', files: ['index.ts', 'README.md'], targets: { 'build--typescript': { inputs: ['production'] }, 'check--typescript': { inputs: ['default'] } } },
        'ts-unrelated': { root: 'libs/ts-unrelated', technology: 'typescript', files: ['other.ts'], targets: { 'check--publint': { inputs: ['default', '{workspaceRoot}/libs/ts-lib/**/*.ts'] } } },
    });
    workspace.write(written);

    const summary = await Effect.runPromise(
        Probe.evaluate(graph, NX_JSON, [
            { _tag: 'LeafSource', ecosystem: 'typescript', project: 'ts-lib', file: 'libs/ts-lib/index.ts', allowedProjects: ['ts-lib'] },
            { _tag: 'Readme', project: 'ts-lib', file: 'libs/ts-lib/README.md' },
        ]),
    );

    expect([summary.results[0]?.falseInvalidations.map(Struct.get('taskId')), summary.readmeAffectedTasks, summary.results[1]?.falseInvalidations.map(Struct.get('taskId'))]).toStrictEqual([['ts-unrelated:check--publint'], 1, ['rasm:check--typescript']]);
});

it('enforces BenchOnlyEdit, TestOnlyEdit, and SharedColorProbe invalidation rules', async ({ workspace }) => {
    const { graph, written } = fixture({
        rasm: { root: '.', technology: 'typescript', files: ['package.json'], targets: { 'check--typescript': { inputs: ['{workspaceRoot}/**/*.ts'] } } },
        '@rasm/color': { root: 'libs/typescript/graphics/color', technology: 'typescript', files: ['color.ts'], targets: { 'build--typescript': { inputs: ['production'] } } },
        '@rasm/consumer': { root: 'libs/consumer', technology: 'typescript', files: ['index.ts'], uses: ['@rasm/color'], targets: { 'check--typescript': { inputs: ['default', '^production'] } } },
        '@rasm/unrelated': { root: 'libs/unrelated', technology: 'typescript', files: ['other.ts'], targets: { 'build--typescript': { inputs: ['default', '{workspaceRoot}/libs/typescript/graphics/color/**/*'] } } },
        'tests-suite': {
            root: 'tests/suite',
            technology: 'vitest',
            files: ['suite.bench.ts', 'suite.test.ts'],
            targets: { build: { inputs: ['default'] }, test: { inputs: ['default'] }, check: { inputs: ['default'] }, bench: { inputs: ['default'] } },
        },
        'tests-leaker': { root: 'tests/leaker', technology: 'vitest', files: ['leaker.test.ts'], targets: { 'test--vitest': { inputs: ['{workspaceRoot}/tests/suite/**/*'] } } },
    });
    workspace.write(written);

    const summary = await Effect.runPromise(
        Probe.evaluate(graph, NX_JSON, [
            { _tag: 'BenchOnlyEdit', ecosystem: 'typescript', project: 'tests-suite', file: 'tests/suite/suite.bench.ts', allowedProjects: ['tests-suite'] },
            { _tag: 'TestOnlyEdit', ecosystem: 'typescript', project: 'tests-suite', file: 'tests/suite/suite.test.ts', allowedProjects: ['tests-suite'] },
            { _tag: 'SharedColorProbe', ecosystem: 'typescript', project: '@rasm/color', file: 'libs/typescript/graphics/color/color.ts', allowedProjects: ['@rasm/color', '@rasm/consumer'] },
        ]),
    );

    expect(summary.results.map(({ falseInvalidations }) => falseInvalidations.map(Struct.get('taskId')).toSorted())).toStrictEqual([['tests-leaker:test--vitest', 'tests-suite:build', 'tests-suite:test'], ['tests-leaker:test--vitest', 'tests-suite:build'], ['@rasm/unrelated:build--typescript']]);
});

it.for([
    { title: 'a raw workspace glob reaching another ecosystem', project: 'rs-leaf', projects: { ...POLYGLOT, 'py-leaf': { ...POLYGLOT['py-leaf'], targets: { check: { inputs: ['default', '{workspaceRoot}/libs/rs-leaf/**/*'] } } } }, want: [['LeafSource', ['py-leaf:check']]] },
    { title: 'a catch-all project selector', project: 'rs-leaf', projects: { ...POLYGLOT, 'py-leaf': { ...POLYGLOT['py-leaf'], targets: { check: { inputs: ['default', { input: 'production', projects: ['*'] }] } } } }, want: [['LeafSource', ['py-leaf:check']]] },
    {
        title: 'a test file leaking into another project build',
        project: 'ts-leaf-test',
        projects: { ...POLYGLOT, 'ts-leaf': { ...POLYGLOT['ts-leaf'], targets: { build: { inputs: ['production', '{workspaceRoot}/tests/ts-leaf/**/*'] }, check: { inputs: ['default', '^production'] } } } },
        want: [
            ['TestFile', ['ts-leaf:build']],
            ['TestOnlyEdit', ['ts-leaf:build']],
        ],
    },
    {
        title: 'a colocated test file its production input excludes',
        project: 'colocated',
        projects: { colocated: { root: 'libs/colocated', technology: 'typescript', files: ['src/app.ts', 'src/app.test.ts'], targets: { build: { inputs: ['default'] }, test: { inputs: ['default'] } } } },
        want: [
            ['LeafSource', []],
            ['TestFile', ['colocated:build']],
        ],
    },
    {
        title: 'a test project production keeps',
        project: 'Rasm.Core.Tests',
        projects: { 'Rasm.Core.Tests': { root: 'tests/dotnet/Rasm.Core.Tests', technology: 'dotnet', files: ['FooTests.cs'], targets: { build: { inputs: ['default'] }, test: { inputs: ['default'], dependsOn: ['build'] } } } },
        want: [['TestFile', []]],
    },
    {
        title: 'a compiled test project whose tests depend on its default-input build',
        project: 'cpp-runtime-tests',
        nxJson: { namedInputs: { default: ['{projectRoot}/**/*', '!{projectRoot}/README.md'], production: ['default', '!{projectRoot}/**/*.{spec,test,bench,media}.*'] } },
        projects: { 'cpp-runtime-tests': { root: 'tests/cpp/runtime', technology: 'cpp', files: ['pool.test.cpp'], targets: { build: { inputs: ['default'] }, test: { inputs: ['default'], dependsOn: ['build'] } } } },
        want: [['TestFile', []]],
    },
])('reports false invalidations from $title exactly', async ({ project, projects, nxJson = NX_JSON, want }, { workspace }) => {
    const { graph, files, written } = fixture(projects);
    workspace.write(written);

    const summary = await Effect.runPromise(
        Probe.evaluate(
            graph,
            nxJson,
            Probe.select(graph, files).filter((probe) => probe.project === project),
        ),
    );

    expect(summary.results.map(({ probe, falseInvalidations }) => [probe._tag, falseInvalidations.map(Struct.get('taskId'))])).toStrictEqual(want);
});
