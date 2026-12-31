import { readJson } from '@nx/devkit';
import { flushChanges, FsTree } from '@nx/devkit/internal';
import { writePackageSchemes } from '@rasm/nx-swift/generators/package-schemes/generator';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Effect, Formatter, Predicate, Record, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { describe, expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const FLAG_KEYS = ['buildForTesting', 'buildForRunning', 'buildForProfiling', 'buildForArchiving', 'buildForAnalyzing'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (tree: FsTree, file: string) => tree.read(file, 'utf-8') ?? '';

const entries = (text: string) =>
    Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.pipeThroughChannel(Xml.elements(['Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry'])),
        Stream.map(({ attributes, children }) => ({ attributes: { ...attributes }, references: children.flatMap((child) => (Predicate.isString(child) ? [] : [{ ...child.attributes }])) })),
        Stream.runCollect,
        Effect.runPromise,
    );

const flagsByTarget = (list: Awaited<ReturnType<typeof entries>>) => Record.fromIterableWith(list, ({ attributes, references }) => [references[0]?.['BlueprintIdentifier'] ?? '', Struct.pick(attributes, FLAG_KEYS)]);

// --- [FIXTURES] ------------------------------------------------------------------------

const SCHEME = 'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme';
const MIXED = 'Fixture.xcworkspace/xcshareddata/xcschemes/Viewer.xcscheme';
const DEFAULT = 'Fixture.xctestplan';
const BENCHMARKS = 'Benchmarks.xctestplan';
const BUILDABLE = Record.fromIterableWith(FLAG_KEYS, (key) => [key, 'YES']);
const FLAGS = { ...BUILDABLE, buildForTesting: 'NO', buildForProfiling: 'NO' };
const TEST_ONLY = { ...Record.map(BUILDABLE, () => 'NO'), buildForTesting: 'YES' };
const PLANNED = `    <TestAction buildConfiguration="Debug">\n        <TestPlans>\n            <TestPlanReference reference="container:${DEFAULT}" default="YES"/>\n            <TestPlanReference reference="container:${BENCHMARKS}"/>\n        </TestPlans>\n    </TestAction>\n`;

const actionEntry = (target: string, container = 'container:', flags: Readonly<Record<string, string>> = FLAGS) =>
    `            <BuildActionEntry ${FLAG_KEYS.map((key) => `${key}="${flags[key] ?? 'YES'}"`).join(' ')}>\n                <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="${container}"/>\n            </BuildActionEntry>\n`;

const schemeText = (actions: readonly string[], tests = PLANNED) =>
    `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7">\n    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">\n        <BuildActionEntries>\n${actions.join('')}        </BuildActionEntries>\n    </BuildAction>\n${tests}</Scheme>\n`;

const testPlanText = (targets: readonly object[]) => `${Formatter.formatJson({ configurations: [{ id: '8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4', name: 'Test Scheme Action', options: {} }], defaultOptions: { codeCoverage: false }, testTargets: targets, version: 1 }, { space: 2 })}\n`;
const testTarget = (name: string) => ({ target: { containerPath: 'container:', identifier: name, name } });

const it = test.extend('tree', ({ workspace, swiftpm }) => {
    workspace.write({
        'nx.json': '{}',
        '.gitignore': '.build\n',
        ...swiftpm({
            'Package.swift': `let package = Package(\n    name: "Fixture",\n    targets: [\n        .target(name: "Core"),\n        .systemLibrary(name: "Shim"),\n        .target(name: "Middle", dependencies: ["Core"]),\n        .executableTarget(name: "Tool", dependencies: ["Middle"]),\n        .testTarget(name: "CoreTests", dependencies: ["Core"]),\n        .testTarget(name: "MiddleTests", dependencies: ["Middle"]),\n        .testTarget(name: "CoreBenchmarks", dependencies: ["Core"], linkerSettings: [.linkedFramework("Metal")]),\n    ]\n)\n`,
        }),
        'Fixture.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/><FileRef location="group:Viewer.xcodeproj"/></Workspace>\n',
        'Viewer.xcodeproj/project.xcproj': '{ "packages": [ { "kind": "local", "path": "." } ] }\n',
        [SCHEME]: schemeText([actionEntry('Core', 'container:', { ...FLAGS, buildForTesting: 'YES' }), actionEntry('Gone')]),
        [MIXED]: schemeText([actionEntry('Viewer', 'container:Viewer.xcodeproj'), actionEntry('Core')], ''),
        [DEFAULT]: testPlanText([{ parallelizable: false, ...testTarget('CoreTests') }, testTarget('GoneTests')]),
        [BENCHMARKS]: testPlanText([testTarget('CoreBenchmarks')]),
    });
    return new FsTree(workspace.root, false);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('package-schemes sync generator', () => {
    it('lists a build entry for each library and executable target the package declares, in declaration order, with the flags of the entry the scheme holds, left to the suites that read it in a test build, and none for a system or test target', async ({ tree }) => {
        await writePackageSchemes(tree);

        await expect(entries(read(tree, SCHEME))).resolves.toStrictEqual(['Core', 'Middle', 'Tool'].map((name) => ({ attributes: FLAGS, references: [{ BuildableIdentifier: 'primary', BlueprintIdentifier: name, BuildableName: name, BlueprintName: name, ReferencedContainer: 'container:' }] })));
    });

    it.for([
        { scope: 'an enabled whole target', options: {}, hosted: [] },
        { scope: 'a disabled target', options: { enabled: false }, hosted: [testTarget('CoreBenchmarks')] },
        { scope: 'selected Swift cases', options: { selectedTests: { suites: [{ name: 'Timing', tests: ['dispatches()'] }] } }, hosted: [testTarget('CoreBenchmarks')] },
        { scope: 'a target skipping cases', options: { skippedTests: ['Timing/dispatches()'] }, hosted: [testTarget('CoreBenchmarks')] },
    ])('fills the default plan when the alternate declares $scope, retaining ordinary variations and options', async ({ options, hosted }, { tree, workspace }) => {
        const core = { parallelizable: false, target: { ...testTarget('CoreTests').target, name: 'Displayed Core Tests' } };
        const other = { target: { ...testTarget('CoreBenchmarks').target, containerPath: 'container:Viewer.xcodeproj', name: 'Viewer Measurements' }, parallelizable: false };
        const alternate = [{ ...testTarget('CoreBenchmarks'), ...options }, testTarget('CoreTests'), { ...testTarget('MiddleTests'), selectedTests: ['Value/loads()'] }, other];
        workspace.write({ [DEFAULT]: testPlanText([core, testTarget('GoneTests'), other]), [BENCHMARKS]: testPlanText([...alternate, testTarget('GoneTests')]) });

        await writePackageSchemes(tree);

        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, DEFAULT).testTargets).toStrictEqual([core, testTarget('MiddleTests'), ...hosted, other]);
        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, BENCHMARKS).testTargets).toStrictEqual(alternate);
    });

    it.for([{ enabled: false }, { selectedTests: ['Timing/dispatches()'] }, { skippedTests: ['Timing/dispatches()'] }])('retains an explicit default membership when the whole hosted suite moves in and out of another plan', async (options, { tree }) => {
        const host = testTarget('CoreBenchmarks');
        const primary = [testTarget('CoreTests'), testTarget('MiddleTests'), { ...host, ...options }];
        tree.write(DEFAULT, testPlanText(primary));

        await writePackageSchemes(tree);

        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, DEFAULT).testTargets).toStrictEqual(primary);

        tree.write(BENCHMARKS, testPlanText([{ ...host, enabled: false }]));
        await writePackageSchemes(tree);

        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, DEFAULT).testTargets).toStrictEqual(primary);
    });

    it('lists the shared header target once and moves only whole hosted suites out of the default plan', async ({ workspace, swiftpm, tree }) => {
        const alternate = [testTarget('MaterialsMetalTests'), { ...testTarget('EffectsMetalTests'), selectedTests: ['Effects/shade()'] }, { ...testTarget('VisionTests'), enabled: false }, testTarget('PlainMetalTests')];
        workspace.write({
            ...swiftpm({
                'Package.swift': `let package = Package(name: "Fixture", products: [
    .library(name: "NativeHeaders", targets: ["NativeHeaders"]),
    .library(name: "Effects", targets: ["Effects", "NativeHeaders"]),
    .library(name: "Rendering", targets: ["Rendering", "NativeHeaders"]),
    .plugin(name: "MetalShaderPlugin", targets: ["MetalShaderPlugin"])
], targets: [
    .target(name: "NativeHeaders"),
    .systemLibrary(name: "Layout"),
    .target(name: "Rendering", dependencies: ["Layout"], plugins: ["MetalShaderPlugin"]),
    .target(name: "Effects", dependencies: ["Rendering"]),
    .plugin(name: "MetalShaderPlugin", capability: .buildTool()),
    .testTarget(name: "Examples", dependencies: ["Effects"]),
    .testTarget(name: "MaterialsMetalTests", linkerSettings: [.linkedFramework("Metal")]),
    .testTarget(name: "EffectsMetalTests", dependencies: ["Effects"], linkerSettings: [.linkedFramework("MetalFX")]),
    .testTarget(name: "VisionTests", linkerSettings: [.linkedFramework("Vision")]),
    .testTarget(name: "PlainMetalTests", dependencies: ["Effects"])
])
`,
            }),
            [DEFAULT]: testPlanText([testTarget('MaterialsMetalTests'), testTarget('GoneTests')]),
            [BENCHMARKS]: testPlanText(alternate),
        });

        await writePackageSchemes(tree);

        const listed = await entries(read(tree, SCHEME));

        expect(listed.map(({ references }) => references[0]?.['BlueprintIdentifier'])).toStrictEqual(['NativeHeaders', 'Rendering', 'Effects']);
        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, DEFAULT).testTargets).toStrictEqual(['Examples', 'EffectsMetalTests', 'VisionTests', 'PlainMetalTests'].map(testTarget));
        expect(readJson<{ readonly testTargets: readonly object[] }>(tree, BENCHMARKS).testTargets).toStrictEqual(alternate);
    });

    it('leaves a scheme building a target outside any package as written', async ({ tree }) => {
        const mixed = read(tree, MIXED);

        await writePackageSchemes(tree);

        expect(read(tree, MIXED)).toBe(mixed);
    });

    it('names each file it rewrites in the details Nx prints, reading no test plan of a scheme building a target outside any package', async ({ workspace, tree }) => {
        const tests = `    <TestAction buildConfiguration="Debug">\n        <TestPlans>\n            <TestPlanReference reference="container:Viewer.xctestplan" default="YES"/>\n        </TestPlans>\n    </TestAction>\n`;
        workspace.write({ [MIXED]: schemeText([actionEntry('Viewer', 'container:Viewer.xcodeproj'), actionEntry('Core')], tests), 'Viewer.xctestplan': 'not a test plan' });

        const { outOfSyncDetails } = await writePackageSchemes(tree);

        expect(outOfSyncDetails.toSorted()).toStrictEqual([DEFAULT, SCHEME]);
    });

    it('leaves a scheme and its default plan listing what SwiftPM declares byte for byte as written, preserving row key order', async ({ workspace, tree }) => {
        const ordered = `{
  "configurations": [{ "id": "8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4", "name": "Test Scheme Action", "options": {} }],
  "defaultOptions": { "codeCoverage": false },
  "testTargets": [
    { "parallelizable": false, "target": { "name": "CoreTests", "containerPath": "container:", "identifier": "CoreTests" } },
    { "target": { "name": "MiddleTests", "containerPath": "container:", "identifier": "MiddleTests" } }
  ],
  "version": 1
}\n`;
        workspace.write({ [SCHEME]: schemeText(['Core', 'Middle', 'Tool'].map((name) => actionEntry(name))), [DEFAULT]: ordered });

        await writePackageSchemes(tree);

        expect(tree.listChanges()).toStrictEqual([]);
    });

    it('changes nothing on a run over its own output', async ({ workspace, tree }) => {
        await writePackageSchemes(tree);
        flushChanges(workspace.root, tree.listChanges());
        const synced = new FsTree(workspace.root, false);

        await writePackageSchemes(synced);

        expect(synced.listChanges()).toStrictEqual([]);
    });

    it('marks transitive unexported test-only targets buildForTesting-only while keeping exported, zero-dependent, shared, and executable targets buildable, and updates flags on transition', async ({ workspace, swiftpm, tree }) => {
        const packageWithHelpers = `let package = Package(
    name: "Fixture",
    products: [.library(name: "TestSupport", targets: ["TestSupport"])],
    targets: [
        .target(name: "Core"),
        .target(name: "Loose"),
        .target(name: "TestSupport"),
        .target(name: "SupportLeaf"),
        .target(name: "SupportMid", dependencies: [.target(name: "SupportLeaf")]),
        .target(name: "Shared", dependencies: ["Core"]),
        .target(name: "App", dependencies: ["Shared"]),
        .executableTarget(name: "Tool", dependencies: ["App"]),
        .testTarget(name: "CoreTests", dependencies: ["Core", "TestSupport", "SupportMid", "Shared"]),
    ]
)\n`;
        workspace.write({ ...swiftpm({ 'Package.swift': packageWithHelpers }), [SCHEME]: schemeText([actionEntry('Core'), actionEntry('SupportLeaf'), actionEntry('Shared', 'container:', TEST_ONLY)]), [DEFAULT]: testPlanText([testTarget('CoreTests')]), [BENCHMARKS]: testPlanText([]) });

        const { outOfSyncDetails } = await writePackageSchemes(tree);
        const byName = flagsByTarget(await entries(read(tree, SCHEME)));

        expect({ outOfSyncDetails, byName }).toStrictEqual({ outOfSyncDetails: [SCHEME], byName: { Core: FLAGS, Loose: FLAGS, TestSupport: FLAGS, SupportLeaf: TEST_ONLY, SupportMid: TEST_ONLY, Shared: FLAGS, App: FLAGS, Tool: FLAGS } });
    });

    it('builds a non-test-only target for every action but testing when every existing scheme entry is test-only', async ({ workspace, swiftpm, tree }) => {
        workspace.write({
            ...swiftpm({ 'Package.swift': `let package = Package(\n    name: "Fixture",\n    targets: [\n        .target(name: "Core"),\n        .target(name: "Helper"),\n        .testTarget(name: "CoreTests", dependencies: ["Helper"]),\n    ]\n)\n` }),
            [SCHEME]: schemeText([actionEntry('Helper', 'container:', TEST_ONLY)]),
            [DEFAULT]: testPlanText([testTarget('CoreTests')]),
        });

        await writePackageSchemes(tree);
        const byName = flagsByTarget(await entries(read(tree, SCHEME)));

        expect(byName).toStrictEqual({ Core: { ...BUILDABLE, buildForTesting: 'NO' }, Helper: TEST_ONLY });
    });
});
