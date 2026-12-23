import { execFileSync } from 'node:child_process';
import { realpathSync } from 'node:fs';
import { join, matchesGlob, relative, resolve } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { pack } from '@rasm/nx-swift/executors/pack/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Array, Formatter, Predicate, Record, Result, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [TYPES] ---------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashedBy = (inputs: readonly unknown[] | undefined) => {
    const [kept, negated] = Array.partition(
        (inputs ?? []).filter(Predicate.isString).map((input) => input.replace('{workspaceRoot}/', '')),
        (input) => (input.startsWith('!') ? Result.fail(input.slice(1)) : Result.succeed(input)),
    );
    return (file: string) => kept.some((input) => matchesGlob(file, input)) && !negated.some((input) => matchesGlob(file, input));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const SHARED = '.config/shared.xcconfig';

const it = test.extend('graph', { scope: 'file' }, async ({ fileWorkspace, xcode }) => {
    vi.stubEnv('XCODE_XCCONFIG_FILE', join(fileWorkspace.root, SHARED));
    const graph = await fileWorkspace.write({ ...xcode, [SHARED]: 'SWIFT_TREAT_WARNINGS_AS_ERRORS = NO\n' }).graph(swiftPlugin, { outputPath: 'dist' });
    vi.unstubAllEnvs();
    return graph;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('inputs of Xcode targets', () => {
    it('hashes each Info.plist and entitlements file xcodebuild resolves for an application in every configuration of its build', async ({ graph, fileWorkspace }) => {
        const { runs } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'build' });
        const located = runs
            .filter((argv) => argv.includes('xcodebuild'))
            .map((argv): readonly string[] => argv.slice(argv.indexOf('xcodebuild')))
            .flatMap(([tool = '', ...words]) =>
                ['Debug', 'Release'].flatMap((configuration) => Schema.decodeSync(Settings)(execFileSync(...fileWorkspace.spawned(tool, ['-showBuildSettings', '-json', ...words.with(words.indexOf('-configuration') + 1, configuration)], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: fileWorkspace.root } })))),
            )
            .flatMap(({ buildSettings: { SRCROOT, INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS } }) => [resolve(SRCROOT, INFOPLIST_FILE), resolve(SRCROOT, CODE_SIGN_ENTITLEMENTS)])
            .map((at) => relative(fileWorkspace.root, realpathSync(at)));

        expect({ resolved: Array.dedupe(located).length, unhashed: located.filter((file) => !hashedBy(graph.nodes['Viewer']?.data.targets?.['build']?.inputs)(file)) }).toStrictEqual({ resolved: 3, unhashed: [] });
    });

    it.for([
        ['Viewer', 'build'],
        ['Viewer', 'install'],
        ['Fixture-Package', 'build'],
        ['Fixture-Package', 'test'],
    ] as const)('hashes into %s:%s the file XCODE_XCCONFIG_FILE names, which xcodebuild applies to each target it builds', ([project, target], { graph }) => {
        expect(hashedBy(graph.nodes[project]?.data.targets?.[target]?.inputs)(SHARED)).toBe(true);
    });

    it('hashes into an application the folder of each package target the products it links reach, and of no other target of that package', ({ graph }) => {
        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashedBy(graph.nodes['Viewer']?.data.targets?.['build']?.inputs)(join(folder, 'source.swift')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    it.for(['build', 'test'])('hashes into the %s of a workspace scheme every module folder, tested or not, with the manifest and the resolved file it links to', (target, { graph }) => {
        const hashed = hashedBy(graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs);

        expect(['libs/Core/Core.swift', 'libs/Middle/Middle.swift', 'libs/Loose/Loose.swift', 'apps/Tool/main.swift', 'Package.swift', 'Package.resolved'].filter((file) => !hashed(file))).toStrictEqual([]);
    });

    it('hashes into the Xcode targets of each graph the file XCODE_XCCONFIG_FILE names at that graph, and none where it names nothing', async ({ workspace, swiftpm, scheme }) => {
        workspace.write({ ...swiftpm({ 'Package.swift': 'let package = Package(name: "Proj", targets: [.target(name: "Lib")])\n' }), 'Sources/Lib/Lib.swift': 'public let lib = 1\n', 'One.xcconfig': '', 'Two.xcconfig': '', ...scheme('Fixture.xcworkspace', 'Proj', { builds: ['Lib'] }) });
        const configured = async (named: string) => {
            vi.stubEnv('XCODE_XCCONFIG_FILE', named);
            const { nodes } = await workspace.graph(swiftPlugin);
            const hashed = hashedBy(nodes['Proj-Package']?.data.targets?.['build']?.inputs);
            return ['One.xcconfig', 'Two.xcconfig'].filter(hashed);
        };

        expect([await configured(join(workspace.root, 'One.xcconfig')), await configured('Two.xcconfig'), await configured('')]).toStrictEqual([['One.xcconfig'], ['Two.xcconfig'], []]);
    });
});

describe('hashes before and after an edit', () => {
    it.for([
        {
            case: 'a source of a build file folder holding a project another plugin infers',
            written: { 'apps/Viewer/Sources/project.json': '{"name":"ViewerSources"}' },
            edited: { 'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n' },
            changed: [{ project: 'Viewer', target: 'build', configuration: 'debug' }],
            kept: [],
        },
        { case: 'a Markdown file in an Xcode project folder', written: { 'apps/Viewer/README.md': '# Viewer\n' }, edited: { 'apps/Viewer/README.md': '# Viewer, edited\n' }, changed: [], kept: [{ project: 'Viewer', target: 'build', configuration: 'debug' }] },
        {
            case: 'the Info.plist an executable excludes from compilation',
            written: {},
            edited: { 'apps/Tool/Info.plist': '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.0.1</string></dict></plist>\n' },
            changed: [{ project: 'Tool', target: 'pack' }],
            kept: [{ project: 'Fixture-Package', target: 'build' }],
        },
        { case: 'a file of a folder an executable excludes', written: {}, edited: { 'apps/Tool/server/main.ts': 'console.log("edited");\n' }, changed: [], kept: [{ project: 'Fixture-Package', target: 'build' }] },
        { case: 'a test target source', written: {}, edited: { 'libs/tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n\n@Test func oneIsStillOne() { #expect(one() == 1) }\n' }, changed: [{ project: 'Fixture-Package', target: 'test' }], kept: [{ project: 'Fixture-Package', target: 'build' }] },
        {
            case: 'a module no product links',
            written: {},
            edited: { 'libs/Loose/Loose.swift': 'public let loose = 1\n' },
            changed: [{ project: 'Fixture-Package', target: 'build' }],
            kept: [
                { project: 'Tool', target: 'pack' },
                { project: 'Viewer', target: 'build', configuration: 'debug' },
            ],
        },
        {
            case: 'a module each product links',
            written: {},
            edited: { 'libs/Core/Core.swift': 'public func one() -> Int { 2 }\n' },
            changed: [
                { project: 'Tool', target: 'pack' },
                { project: 'Viewer', target: 'build', configuration: 'debug' },
            ],
            kept: [],
        },
    ])('rehashes only the tasks reading $case on its edit', async ({ written, edited, changed, kept }, { workspace, xcode }) => {
        const hashes = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
            return Promise.all([...changed, ...kept].map((task) => workspace.hashed({ graph, ...task })));
        };
        workspace.write({ ...xcode, ...written });
        const before = await hashes();
        workspace.write(edited);
        const after = await hashes();

        expect(after.map((hash, index) => hash !== before[index])).toStrictEqual([...changed.map(() => true), ...kept.map(() => false)]);
    });

    it('rehashes the test task of a workspace scheme and keeps its build on an edit to its default test plan', async ({ workspace, xcode, scheme }) => {
        const plan = (name: string) => Formatter.formatJson({ configurations: [{ id: '8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4', name, options: {} }], defaultOptions: {}, testTargets: [{ target: { containerPath: 'container:', identifier: 'CoreTests', name: 'CoreTests' } }], version: 1 });
        const hashes = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
            return Promise.all(['build', 'test'].map((target) => workspace.hashed({ graph, project: 'Fixture-Package', target })));
        };
        workspace.write({ ...xcode, ...scheme('Fixture.xcworkspace', 'Fixture', { builds: ['Core', 'Middle', 'Loose', 'Tool'], plans: ['Fixture'], projects: ['apps/Viewer/Viewer.xcodeproj'] }), 'Fixture.xctestplan': plan('Test Scheme Action') });
        const before = await hashes();
        workspace.write({ 'Fixture.xctestplan': plan('Edited') });

        const after = await hashes();

        expect(after.map((hash, index) => hash !== before[index])).toStrictEqual([false, true]);
    });

    it('rehashes the test of a standalone package and keeps its build on an edit to a test target source', async ({ workspace, swiftpm }) => {
        const hashes = async () => {
            const graph = await workspace.graph(swiftPlugin);
            return Promise.all(['build', 'test'].map((target) => workspace.hashed({ graph, project: 'Standalone', target })));
        };
        workspace.write({
            ...swiftpm({ 'standalone/Package.swift': 'let package = Package(name: "Standalone", targets: [.executableTarget(name: "cli"), .testTarget(name: "CliTests", dependencies: ["cli"])])\n' }),
            'standalone/Sources/cli/main.swift': 'print("cli")\n',
            'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n@Test func ok() { #expect(true) }\n',
        });
        const before = await hashes();
        workspace.write({ 'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n@Test func ok() { #expect(1 == 1) }\n' });

        const after = await hashes();

        expect(after.map((hash, index) => hash !== before[index])).toStrictEqual([false, true]);
    });

    it('rehashes the release pack of an application on an edit to the ExportOptions plist the plugin names, handing that plist to the pack', async ({ workspace, xcode, plist }) => {
        const exportOptions = '.config/xcode/ExportOptions.plist';
        const packed = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist', exportOptions });
            const { exportOptions: handed } = await workspace.targetOptions(pack.options, { graph, project: 'Viewer', target: 'pack', configuration: 'release' });
            return [await workspace.hashed({ graph, project: 'Viewer', target: 'pack', configuration: 'release' }), handed] as const;
        };
        workspace.write({ ...xcode, [exportOptions]: plist({ method: 'developer-id' }) });
        const [before] = await packed();
        workspace.write({ [exportOptions]: plist({ method: 'developer-id', signingStyle: 'manual' }) });
        const [after, handed] = await packed();

        expect({ rehashed: after !== before, handed }).toStrictEqual({ rehashed: true, handed: exportOptions });
    });
});

describe('inputs of packages', () => {
    it('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', async ({ workspace, swiftpm }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'packages/kit/Package.swift': 'let package = Package(name: "KitPackage", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit")])\n',
                    'packages/consumer/Package.swift': 'let package = Package(name: "Consumer", dependencies: [.package(path: "../kit")], targets: [.executableTarget(name: "Consumer", dependencies: [.product(name: "Kit", package: "kit")])])\n',
                    'packages/other/Package.swift': 'let package = Package(name: "Other", targets: [.executableTarget(name: "Other")])\n',
                }),
                'packages/kit/Sources/Kit/Kit.swift': 'public let kit = "kit"\n',
                'packages/consumer/Sources/Consumer/main.swift': 'import Kit\nprint(kit)\n',
                'packages/other/Sources/Other/main.swift': 'print("other")\n',
            })
            .graph(swiftPlugin);
        const compiled = ['packages/consumer', 'packages/kit'].flatMap((folder) =>
            Schema.decodeSync(Described)(execFileSync(...workspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' }))).targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source))),
        );
        const hashed = hashedBy(graph.nodes['Consumer']?.data.targets?.['build']?.inputs);

        expect({ compiled: compiled.length, unhashed: compiled.filter((file) => !hashed(file)), foreign: hashed('packages/other/Sources/Other/main.swift') }).toStrictEqual({ compiled: 2, unhashed: [], foreign: false });
    });

    it('hashes a shader folder a target excludes from compilation, the notes beside it excepted, and the files targetInputs names for a library into the package using it alone', async ({ workspace, swiftpm }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'Package.swift':
                        'let package = Package(name: "MetalSuite", platforms: [.macOS(.v27)], targets: [.systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"), .target(name: "Effects", dependencies: ["VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["Metal"], plugins: ["MetalCompiler"]), .target(name: "Plain", path: "libs/swift/ui/Plain"), .plugin(name: "MetalCompiler", capability: .buildTool())])\n',
                }),
                'Plugins/MetalCompiler/Plugin.swift': 'import PackagePlugin\n@main struct MetalCompiler: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
                'tools/interface.cmake': 'file(SHA256 vector.h digest)\n',
                'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
                'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
                'libs/swift/ui/Effects/Effects.swift': 'public let effects = 1\n',
                'libs/swift/ui/Effects/Metal/demo.metal': '#include <metal_stdlib>\n',
                'libs/swift/ui/Effects/Metal/README.md': '# Notes\n',
                'libs/swift/ui/Plain/Plain.swift': 'public let plain = 1\n',
            })
            .graph(swiftPlugin, { targetInputs: { 'libs/cpp/graphics/vector': ['tools/interface.cmake'] } });
        const hashed = hashedBy(graph.nodes['MetalSuite']?.data.targets?.['build']?.inputs);

        expect({ owners: Record.keys(Record.filter(graph.nodes, ({ data }) => hashedBy(data.targets?.['build']?.inputs)('tools/interface.cmake'))), shader: hashed('libs/swift/ui/Effects/Metal/demo.metal'), notes: hashed('libs/swift/ui/Effects/Metal/README.md') }).toStrictEqual({
            owners: ['MetalSuite'],
            shader: true,
            notes: false,
        });
    });
});
