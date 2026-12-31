import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { basename, join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { Traversal } from '@rasm/nx/traversal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Schema, Struct } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { expect, vi } from 'vitest';
import { it } from '#/installed';

// --- [TYPES] ---------------------------------------------------------------------------

class TestNode extends Schema.Opaque<TestNode>()(Schema.Struct({ nodeType: Schema.String, nodeIdentifier: Schema.optionalKey(Schema.String), result: Schema.optionalKey(Schema.String), children: Schema.optionalKey(Schema.Array(Schema.suspend((): Schema.Codec<TestNode> => TestNode))) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSummary = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct(Struct.Record(['passedTests', 'totalTestCount'], Schema.Int))));
const decodeTests = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ testNodes: Schema.Array(TestNode) })));

const cases = (workspace: Workspace, bundle: string) => {
    const { testNodes } = decodeTests(execFileSync(...workspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'tests', '--path', bundle, '--compact'], { encoding: 'utf-8' })));
    return Traversal.from(testNodes, (node) => node.children ?? [])
        .filter(({ nodeType }) => nodeType === 'Test Case')
        .map(({ nodeIdentifier = '', result = '' }) => [nodeIdentifier, result] as const);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const test = it
    .extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
        fileWorkspace.write({ ...xcode, ...swiftpm({ 'packages/cli/Package.swift': 'let package = Package(name: "Cli", targets: [.executableTarget(name: "Cli")])\n' }), 'packages/cli/Sources/Cli/main.swift': 'print("cli")\n' }).graph(swiftPlugin, { outputPath: 'dist' }),
    )
    .extend('materials', async ({ workspace, swiftpm, scheme }) => {
        vi.stubEnv('XCODE_XCCONFIG_FILE', undefined);
        const producer = 'rasm-materials';
        const artifact = { output: 'librasm-materials.dylib', variable: 'MATERIALS_LIBRARY' };
        const folder = `native builds/Release/${producer}`;
        const alternate = `native builds/Extra/${producer}`;
        const outputs = [folder, alternate].map((directory) => `{workspaceRoot}/${directory}`);
        const plans = { Mixed: ['PlainMetalTests', 'MaterialsMetalTests', 'EffectsMetalTests', 'VisionTests'], Device: ['MaterialsMetalTests', 'EffectsMetalTests'] };
        const graph = await workspace
            .write({
                ...swiftpm({
                    'Package.swift': `let package = Package(name: "Shading", platforms: [.macOS(.v27)], targets: [
    .systemLibrary(name: "MaterialsLayout", path: "native"),
    .target(name: "Materials", dependencies: ["MaterialsLayout"]),
    .testTarget(name: "PlainMetalTests", dependencies: ["Materials"]),
    .testTarget(name: "MaterialsMetalTests", dependencies: ["Materials"], linkerSettings: [.linkedFramework("Metal")]),
    .testTarget(name: "EffectsMetalTests", linkerSettings: [.linkedFramework("MetalFX")]),
    .testTarget(name: "VisionTests", linkerSettings: [.linkedFramework("Vision")])
])
`,
                }),
                'nx.json': Formatter.formatJson({ pluginsConfig: { '@rasm/nx': { hostChannels: { metal: ['gpu', 'display'], vision: ['gpu'] } } } }),
                'native/project.json': Formatter.formatJson({ name: producer, targets: { build: { executor: 'nx:noop', outputs } } }),
                'native/CMakeLists.txt': 'add_library(rasm-materials SHARED materials.mm)\n',
                'native/materials.mm': 'int version() { return 1; }\n',
                'native/module.modulemap': 'module MaterialsLayout [system] { header "materials.h" export * }\n',
                'native/materials.h': 'int version(void);\n',
                'Sources/Materials/Materials.swift': 'import MaterialsLayout\n',
                ...Record.fromIterableWith(plans.Mixed, (name) => [`Tests/${name}/Cases.swift`, 'import Testing\n@Suite struct Preview { @Test func draw() {}\n@Test func inspect() {} }\n']),
                ...scheme('Shading.xcworkspace', 'Shading', { builds: ['Materials'], plans: Record.keys(plans) }),
                ...Record.mapEntries(plans, (members, plan) => [`${plan}.xctestplan`, Formatter.formatJson({ testTargets: members.map((name) => ({ target: { containerPath: 'container:', identifier: name, name } })) })]),
            })
            .graph(swiftPlugin, { outputPath: '.artifacts/swift/{projectName}', suiteArtifacts: { MaterialsMetalTests: { project: producer, ...artifact } } });
        return {
            graph,
            build: { graph, project: 'Shading-Package', target: 'build-for-testing' },
            suite: (project: string, configuration?: string) => ({ graph, project, target: 'test-host', configuration }),
            producer,
            artifact,
            folder,
            alternate,
            publish: () =>
                workspace.write({
                    [`${folder}/${artifact.output}`]: 'selected library',
                    [`${folder}/rasm-materials.metallib`]: 'library companion',
                    [`${folder}/rasm-materials.json`]: 'configuration companion',
                    [`${folder}/rasm-materials-processor`]: 'processor',
                    [`${folder}/${artifact.output}.dSYM/Contents/Resources/DWARF/${artifact.output}`]: 'symbols',
                    [`native builds/Newer/${producer}/${artifact.output}`]: 'unrelated preset',
                }),
        };
    });

// --- [TESTS] ---------------------------------------------------------------------------

test('writes each declared output of a build where swift build puts the product, writing nothing else in the workspace', async ({ graph, fileWorkspace }) => {
    const { commands } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Cli', target: 'build' });
    const scratchPaths = commands.flat().filter((_, index, words) => words[index - 1] === '--scratch-path');
    const before = fileWorkspace.files('tmp', ...scratchPaths);

    const { success } = await fileWorkspace.execute(runExecutor, { graph, project: 'Cli', target: 'build' });
    const declared = Workspace.outputs({ graph, project: 'Cli', target: 'build' });

    expect({ success, written: declared.filter((output) => existsSync(join(fileWorkspace.root, output))).map((output) => basename(output)), files: fileWorkspace.files('tmp', ...scratchPaths) }).toStrictEqual({ success: true, written: ['Cli'], files: before });
});

it('runs the changed assertion after replacing the package products at the same workspace path', async ({ workspace, xcode }) => {
    const graph = await workspace.write(xcode).graph(swiftPlugin, { outputPath: 'dist' });
    const task = { graph, project: 'Fixture-Package', target: 'test' };
    const { results: [directory = ''] = [] } = await workspace.targetOptions(runExecutor.options, task);
    const bundle = join(workspace.root, directory, '1.xcresult');
    const summary = () => decodeSummary(execFileSync(...workspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', bundle, '--compact'], { encoding: 'utf-8' })));

    await expect(workspace.execute(runExecutor, task)).resolves.toStrictEqual({ success: true });
    expect(summary()).toStrictEqual({ passedTests: 1, totalTestCount: 1 });

    workspace.write({
        'libs/Core/Core.swift': 'public func one() -> Int { 2 }\n',
        'libs/tests/CoreTests/CoreTests.swift': `import Core
import Darwin
import Testing

@Suite struct Revision {
    @Test func changed() { #expect(one() == 2) }
    @Test func child() async { await #expect(processExitsWith: .exitCode(23)) { exit(23) } }
}
`,
    });

    await expect(workspace.execute(runExecutor, task)).resolves.toStrictEqual({ success: true });
    expect(summary()).toStrictEqual({ passedTests: 2, totalTestCount: 2 });
    expect(Record.fromEntries(cases(workspace, bundle))).toStrictEqual({ 'Revision/changed()': 'Passed', 'Revision/child()': 'Passed' });
    expect(readdirSync(join(workspace.root, directory))).toStrictEqual(['1.xcresult']);
});

it('keeps the crash bundle and runs the identically named test in its sibling suite', async ({ workspace, swiftpm }) => {
    const marker = join(workspace.root, 'interrupted');
    workspace.write({
        ...swiftpm({ 'Package.swift': 'let package = Package(name: "Loops", platforms: [.macOS(.v27)], products: [.library(name: "Loops", targets: ["Loops"])], targets: [.target(name: "Loops"), .testTarget(name: "LoopsTests")])\n' }),
        'Sources/Loops/Loops.swift': 'public let loops = 1\n',
        'Tests/LoopsTests/LoopsTests.swift': `import Darwin
import Foundation
import Testing

@Suite struct First {
    @Test("Ends") func ends() throws {
        do {
            try Data().write(to: URL(filePath: ${Formatter.formatJson(marker)}), options: .withoutOverwriting)
            abort()
        } catch CocoaError.fileWriteFileExists {}
    }
}

@Suite struct Second {
    @Test("Ends") func ends() {}
    @Test(arguments: 1...3) func two(_ value: Int) { #expect(value > 0) }
}
`,
    });
    const shared = ['-destination', 'platform=macOS,arch=arm64,variant=macos', '-testProductsPath', 'Loops.xctestproducts'] as const;
    const context = workspace.context({ graph: { nodes: { Loops: { name: 'Loops', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Loops', target: 'test' });
    const commands = [['xcodebuild', 'build-for-testing', '-scheme', 'Loops', '-derivedDataPath', 'DerivedData', ...shared]];
    const checks = [['xcodebuild', 'test-without-building', ...shared, '-only-testing:LoopsTests', '-parallel-testing-enabled', 'NO']];
    const directory = join(workspace.root, 'results/Loops');
    const run = workspace.capture(() => runExecutor({ commands, checks, results: ['results/Loops'] }, context));

    await expect(run).rejects.toBeInstanceOf(AggregateError);

    const first = cases(workspace, join(directory, '1.xcresult'));
    const identified = first.some(([id, result]) => id === 'First/ends()' && result === 'Failed');
    const reason = { _tag: 'Refused', detail: 'a test process ended during attempt 1', findings: [identified ? 'LoopsTests/First/ends()' : 'Xcode did not identify the interrupted test'] };

    expect(existsSync(marker)).toBe(true);
    await expect(run).rejects.toHaveProperty('errors', expect.arrayContaining([expect.objectContaining({ reason })]));
    expect(Record.fromEntries(cases(workspace, join(directory, '2.xcresult')))).toStrictEqual({ ...(!identified && { 'First/ends()': 'Passed' }), 'Second/ends()': 'Passed', 'Second/two(_:)': 'Passed' });
    expect(readdirSync(directory).toSorted()).toStrictEqual(['1.xcresult', '2.xcresult']);
});

test('builds the native library ahead of the one suite configured with it', async ({ workspace, materials: { graph, build, suite, artifact, producer } }) => {
    const material = suite('MaterialsMetalTests');
    const others = [build, { ...build, target: 'test' }, suite('EffectsMetalTests'), suite('VisionTests')];
    const scheduled = ({ project, target }: { readonly project: string; readonly target: string }) => Record.keys(createTaskGraph(graph, {}, [project], [target], undefined, {}).tasks);
    const options = await Promise.all([material, suite('MaterialsMetalTests', 'device'), ...others].map((task) => workspace.targetOptions(runExecutor.options, task)));
    const artifacts = options.map((chosen) => chosen.artifact);

    expect(scheduled(material)).toContain(`${producer}:build`);
    expect(others.flatMap(scheduled)).not.toContain(`${producer}:build`);
    expect(graph.nodes[material.project]?.data.targets?.['test-host']?.inputs).toContainEqual({ dependentTasksOutputFiles: `**/${producer}/*` });
    expect(artifacts).toStrictEqual([artifact, artifact, undefined, undefined, undefined, undefined]);
});

test('runs each bundle from the products of its plan, with its own library and channels, past one that crashed and failed', async ({ workspace, recordXcode, materials: { build, suite, artifact, folder, publish } }) => {
    const targetName = 'MaterialsMetalTests';
    const interrupted = 'Preview/draw()';
    const survivor = 'Preview/inspect()';
    const testIdentifierURL = `test://com.apple.xcode/Shading/${targetName}/${interrupted}`;
    const library = `TEST_RUNNER_${artifact.variable}`;
    const { launches, path } = recordXcode(
        [
            { restart: true, status: 65, failures: [{ targetName, testIdentifierString: interrupted, testIdentifierURL, failureText: 'Crash: SIGABRT' }], details: { testIdentifier: interrupted, testIdentifierURL, testResult: 'Failed' } },
            { status: 65, failures: [{ targetName, testIdentifierString: survivor, failureText: 'Expectation failed: no material' }] },
            {},
            {},
            {},
        ],
        { identifiers: [`${targetName}/${interrupted}`, `${targetName}/${survivor}`, 'EffectsMetalTests/Preview/inspect()'], variables: [library, 'MTL_DEBUG_LAYER', 'DISPLAY'] },
    );
    vi.stubEnv(library, undefined);
    vi.stubEnv('MTL_DEBUG_LAYER', '1');
    vi.stubEnv('DISPLAY', 'isolated');
    publish();

    await expect(workspace.execute(runExecutor, build)).resolves.toStrictEqual({ success: true });

    const material = suite(targetName);

    await expect(workspace.execute(runExecutor, material)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }, { reason: { _tag: 'Refused', findings: [`${targetName}/${interrupted}`] } }, { reason: { _tag: 'Exited', code: 65 } }] });

    const neighbor = suite('EffectsMetalTests');
    const device = suite('MaterialsMetalTests', 'device');
    const vision = suite('VisionTests');

    await expect(workspace.execute(runExecutor, neighbor)).resolves.toStrictEqual({ success: true });
    await expect(workspace.execute(runExecutor, device)).resolves.toStrictEqual({ success: true });
    await expect(workspace.execute(runExecutor, vision)).resolves.toStrictEqual({ success: true });

    const activity = launches();
    const builds = activity.filter(({ action }) => action === 'build-for-testing');
    const tests = activity.filter(({ action }) => action === 'test-without-building');
    const [mixed, alone] = builds.map(({ args }) => args[args.indexOf('-testProductsPath') + 1]);
    const channels = { MTL_DEBUG_LAYER: '1', DISPLAY: 'isolated' };
    const native = { [library]: path(folder) };

    expect(builds.map(({ args }) => args[args.indexOf('-testPlan') + 1])).toStrictEqual(['Mixed', 'Device']);
    expect(activity.filter(({ action, env }) => action !== 'test-without-building' && library in env)).toStrictEqual([]);
    expect(activity.map(({ action }) => action)).toStrictEqual(expect.arrayContaining(['enumerate', 'test-details', 'summary']));
    expect(tests[1]?.args.filter((word) => word.startsWith('-only-testing:'))).toStrictEqual([`-only-testing:${targetName}/${survivor}`]);
    expect(
        Workspace.outputs(material)
            .flatMap((output) => readdirSync(path(output)))
            .toSorted(),
    ).toStrictEqual(['1.xcresult', '2.xcresult']);
    expect(tests.map(({ origin }) => origin)).toStrictEqual([mixed, mixed, mixed, alone, mixed]);
    expect(tests.map(({ env }) => env)).toStrictEqual([{ ...channels, ...native }, { ...channels, ...native }, channels, { ...channels, ...native }, { MTL_DEBUG_LAYER: '1' }]);
    expect([neighbor, device, vision].flatMap(Workspace.outputs).map((output) => readdirSync(path(output)))).toStrictEqual([['1.xcresult'], ['1.xcresult'], ['1.xcresult']]);
});

test.for(['missing', 'ambiguous'])('does not start Xcode when the declared library is %s', async (state, { workspace, recordXcode, materials: { suite, artifact, folder, alternate, publish } }) => {
    const { launches } = recordXcode([]);
    const selected = `${folder}/${artifact.output}`;
    const extra = `${alternate}/${artifact.output}`;
    const missing = state === 'missing';
    publish().write(missing ? { [selected]: null } : { [extra]: 'another library' });

    await expect(workspace.execute(runExecutor, suite('MaterialsMetalTests'))).rejects.toMatchObject({ subject: artifact.variable, reason: missing ? { _tag: 'Missing', expected: artifact.output } : { _tag: 'Ambiguous', candidates: [extra, selected] } });
    expect(launches()).toStrictEqual([]);
});
