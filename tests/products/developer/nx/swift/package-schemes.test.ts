import { readJson } from '@nx/devkit';
import { flushChanges, FsTree } from '@nx/devkit/internal';
import { generate } from '@rasm/nx-swift/generators/package-schemes/generator';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Predicate, Record, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import { describe, expect } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGE = `${Fixture.TOOLS}let package = Package(\n    name: "Fixture",\n    targets: [\n        .target(name: "Core"),\n        .systemLibrary(name: "Shim"),\n        .target(name: "Middle", dependencies: ["Core"]),\n        .executableTarget(name: "Tool", dependencies: ["Middle"]),\n        .testTarget(name: "CoreTests", dependencies: ["Core"]),\n        .testTarget(name: "MiddleTests", dependencies: ["Middle"]),\n        .testTarget(name: "CoreBenchmarks", dependencies: ["Core"]),\n    ]\n)\n`;
const SCHEME = 'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme';
const MIXED = 'Fixture.xcworkspace/xcshareddata/xcschemes/Viewer.xcscheme';
const DEFAULT = 'Fixture.xctestplan';
const BENCHMARKS = 'Benchmarks.xctestplan';
const FLAG_KEYS = ['buildForTesting', 'buildForRunning', 'buildForProfiling', 'buildForArchiving', 'buildForAnalyzing'] as const;
const FLAGS = { buildForTesting: 'YES', buildForRunning: 'YES', buildForProfiling: 'NO', buildForArchiving: 'YES', buildForAnalyzing: 'YES' } as const;
const TEST_ONLY_FLAGS = { buildForTesting: 'YES', buildForRunning: 'NO', buildForProfiling: 'NO', buildForArchiving: 'NO', buildForAnalyzing: 'NO' } as const;
const ALL_YES_FLAGS = { buildForTesting: 'YES', buildForRunning: 'YES', buildForProfiling: 'YES', buildForArchiving: 'YES', buildForAnalyzing: 'YES' } as const;
const ENTRY = (target: string, container = 'container:', flags: Readonly<Record<string, string>> = FLAGS) =>
    `            <BuildActionEntry ${FLAG_KEYS.map((key) => `${key}="${flags[key] ?? 'YES'}"`).join(' ')}>\n                <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="${container}"/>\n            </BuildActionEntry>\n`;
const PLANNED = `    <TestAction buildConfiguration="Debug">\n        <TestPlans>\n            <TestPlanReference reference="container:${DEFAULT}" default="YES"/>\n            <TestPlanReference reference="container:${BENCHMARKS}"/>\n        </TestPlans>\n    </TestAction>\n`;
const BUILT = (entries: readonly string[], tests = PLANNED) =>
    `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7">\n    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">\n        <BuildActionEntries>\n${entries.join('')}        </BuildActionEntries>\n    </BuildAction>\n${tests}</Scheme>\n`;
const TESTED = (targets: readonly object[]) => `${Formatter.formatJson({ configurations: [{ id: '8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4', name: 'Test Scheme Action', options: {} }], defaultOptions: { codeCoverage: false }, testTargets: targets, version: 1 }, { space: 2 })}\n`;
const TARGET = (name: string) => ({ target: { containerPath: 'container:', identifier: name, name } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (tree: FsTree, file: string) => tree.read(file, 'utf-8') ?? '';

const flagsByTarget = (list: readonly { readonly references: readonly Readonly<Record.ReadonlyRecord<string, string>>[] }[]) =>
    Record.fromEntries(
        list.map((entry) => {
            const row = new Map<string, unknown>(Record.toEntries(entry));
            return [entry.references[0]?.['BlueprintIdentifier'] ?? '', Record.fromEntries(FLAG_KEYS.map((key) => [key, row.get(key)]))] as const;
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('tree', ({ workspace }) => {
        workspace.write({
            'nx.json': '{}',
            '.gitignore': '.build\n',
            'Package.swift': PACKAGE,
            'Fixture.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/><FileRef location="group:Viewer.xcodeproj"/></Workspace>\n',
            'Viewer.xcodeproj/project.xcproj': '{ "packages": [ { "kind": "local", "path": "." } ] }\n',
            [SCHEME]: BUILT([ENTRY('Core'), ENTRY('Gone')]),
            [MIXED]: BUILT([ENTRY('Viewer', 'container:Viewer.xcodeproj'), ENTRY('Core')], ''),
            [DEFAULT]: TESTED([{ parallelizable: false, ...TARGET('CoreTests') }, TARGET('GoneTests')]),
            [BENCHMARKS]: TESTED([TARGET('CoreBenchmarks')]),
        });
        return new FsTree(workspace.root, false);
    })
    .extend(
        'entries',
        ({}) =>
            (text: string) =>
                Stream.make(text).pipe(
                    Stream.pipeThroughChannel(Xml.decodeString()),
                    Stream.pipeThroughChannel(Xml.elements(['Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry'])),
                    Stream.map(({ attributes, children }) => ({ ...attributes, references: children.flatMap((child) => (Predicate.isString(child) ? [] : [{ ...child.attributes }])) })),
                    Stream.runCollect,
                    Effect.runPromise,
                ),
    );

describe('package-schemes sync generator', () => {
    test('lists a build entry for each library and executable target the package declares, in declaration order, with the flags of the entry the scheme holds, and none for a system or test target', async ({ tree, entries }) => {
        await generate(tree);

        await expect(entries(read(tree, SCHEME))).resolves.toStrictEqual(['Core', 'Middle', 'Tool'].map((name) => ({ ...FLAGS, references: [{ BuildableIdentifier: 'primary', BlueprintIdentifier: name, BuildableName: name, BlueprintName: name, ReferencedContainer: 'container:' }] })));
    });

    test('lists in the default plan each test target of the package no other plan of the scheme lists, keeping the options it states for a target it already lists', async ({ tree }) => {
        const benchmarks = read(tree, BENCHMARKS);

        await generate(tree);

        expect({ listed: readJson<{ readonly testTargets: readonly object[] }>(tree, DEFAULT).testTargets, benchmarks: read(tree, BENCHMARKS) }).toStrictEqual({
            listed: [{ parallelizable: false, ...TARGET('CoreTests') }, TARGET('MiddleTests')],
            benchmarks,
        });
    });

    test('leaves a scheme building a target outside any package as written', async ({ tree }) => {
        const mixed = read(tree, MIXED);

        await generate(tree);

        expect(read(tree, MIXED)).toBe(mixed);
    });

    test('names each file it rewrites in the details Nx prints, reading no test plan of a scheme building a target outside any package', async ({ workspace, tree }) => {
        const tests = `    <TestAction buildConfiguration="Debug">\n        <TestPlans>\n            <TestPlanReference reference="container:Viewer.xctestplan" default="YES"/>\n        </TestPlans>\n    </TestAction>\n`;
        workspace.write({ [MIXED]: BUILT([ENTRY('Viewer', 'container:Viewer.xcodeproj'), ENTRY('Core')], tests), 'Viewer.xctestplan': 'not a test plan' });

        const { outOfSyncDetails } = await generate(tree);

        expect(outOfSyncDetails.toSorted()).toStrictEqual([DEFAULT, SCHEME]);
    });

    test('leaves a scheme and its default plan listing what SwiftPM declares byte for byte as written', async ({ workspace, tree }) => {
        workspace.write({ [SCHEME]: BUILT(['Core', 'Middle', 'Tool'].map((name) => ENTRY(name))), [DEFAULT]: TESTED([TARGET('CoreTests'), TARGET('MiddleTests')]) });

        await generate(tree);

        expect(tree.listChanges()).toStrictEqual([]);
    });

    test('changes nothing on a run over its own output', async ({ workspace, tree }) => {
        await generate(tree);
        flushChanges(workspace.root, tree.listChanges());
        const synced = new FsTree(workspace.root, false);

        await generate(synced);

        expect(synced.listChanges()).toStrictEqual([]);
    });

    test('marks transitive unexported test-only targets buildForTesting-only while keeping exported, zero-dependent, shared, and executable targets buildable, and updates flags on transition', async ({ workspace, tree, entries }) => {
        const packageWithHelpers = `${Fixture.TOOLS}let package = Package(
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
        workspace.write({
            'Package.swift': packageWithHelpers,
            [SCHEME]: BUILT([ENTRY('Core'), ENTRY('SupportLeaf'), ENTRY('Shared', 'container:', TEST_ONLY_FLAGS)]),
            [DEFAULT]: TESTED([TARGET('CoreTests')]),
        });

        const { outOfSyncDetails } = await generate(tree);
        const byName = flagsByTarget(await entries(read(tree, SCHEME)));

        expect({
            outOfSyncDetails,
            byName,
        }).toStrictEqual({
            outOfSyncDetails: [SCHEME],
            byName: {
                Core: FLAGS,
                Loose: FLAGS,
                TestSupport: FLAGS,
                SupportLeaf: TEST_ONLY_FLAGS,
                SupportMid: TEST_ONLY_FLAGS,
                Shared: FLAGS,
                App: FLAGS,
                Tool: FLAGS,
            },
        });
    });

    test('falls back to all-YES flags for non-test-only targets when every existing scheme entry is test-only', async ({ workspace, tree, entries }) => {
        workspace.write({
            'Package.swift': `${Fixture.TOOLS}let package = Package(\n    name: "Fixture",\n    targets: [\n        .target(name: "Core"),\n        .target(name: "Helper"),\n        .testTarget(name: "CoreTests", dependencies: ["Helper"]),\n    ]\n)\n`,
            [SCHEME]: BUILT([ENTRY('Helper', 'container:', TEST_ONLY_FLAGS)]),
            [DEFAULT]: TESTED([TARGET('CoreTests')]),
        });

        await generate(tree);
        const byName = flagsByTarget(await entries(read(tree, SCHEME)));

        expect(byName).toStrictEqual({ Core: ALL_YES_FLAGS, Helper: TEST_ONLY_FLAGS });
    });
});
