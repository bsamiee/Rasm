import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { basename, join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { Traversal } from '@rasm/nx/traversal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Schema, Struct } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSummary = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct(Struct.Record(['passedTests', 'totalTestCount'], Schema.Int))));
class TestNode extends Schema.Opaque<TestNode>()(Schema.Struct({ nodeType: Schema.String, nodeIdentifier: Schema.optionalKey(Schema.String), result: Schema.optionalKey(Schema.String), children: Schema.optionalKey(Schema.Array(Schema.suspend((): Schema.Codec<TestNode> => TestNode))) })) {}
const decodeTests = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ testNodes: Schema.Array(TestNode) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
    fileWorkspace.write({ ...xcode, ...swiftpm({ 'packages/cli/Package.swift': 'let package = Package(name: "Cli", targets: [.executableTarget(name: "Cli")])\n' }), 'packages/cli/Sources/Cli/main.swift': 'print("cli")\n' }).graph(swiftPlugin, { outputPath: 'dist' }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it('writes each declared output of a build where swift build puts the product, writing nothing else in the workspace', async ({ graph, fileWorkspace }) => {
    const { commands } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Cli', target: 'build' });
    const scratchPaths = commands.flat().filter((_, index, words) => words[index - 1] === '--scratch-path');
    const before = fileWorkspace.files('tmp', ...scratchPaths);

    const { success } = await fileWorkspace.execute(runExecutor, { graph, project: 'Cli', target: 'build' });
    const declared = Workspace.outputs({ graph, project: 'Cli', target: 'build' });

    expect({ success, written: declared.filter((output) => existsSync(join(fileWorkspace.root, output))).map((output) => basename(output)), files: fileWorkspace.files('tmp', ...scratchPaths) }).toStrictEqual({ success: true, written: ['Cli'], files: before });
});

it('runs each test of a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
    vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
    vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));
    const { results: [directory = ''] = [] } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Fixture-Package', target: 'test' });

    const { success } = await fileWorkspace.execute(runExecutor, { graph, project: 'Fixture-Package', target: 'test' });

    const summary = decodeSummary(execFileSync(...fileWorkspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', join(fileWorkspace.root, directory, '1.xcresult'), '--compact'], { encoding: 'utf-8' })));

    expect({ success, ...summary }).toStrictEqual({ success: true, passedTests: 1, totalTestCount: 1 });
});

it('keeps the crash bundle and runs the identically named test in its sibling suite', async ({ workspace, swiftpm }) => {
    workspace.write({
        ...swiftpm({ 'Package.swift': 'let package = Package(name: "Loops", platforms: [.macOS(.v27)], products: [.library(name: "Loops", targets: ["Loops"])], targets: [.target(name: "Loops"), .testTarget(name: "LoopsTests")])\n' }),
        'Sources/Loops/Loops.swift': 'public let loops = 1\n',
        'Tests/LoopsTests/LoopsTests.swift': `import Darwin
import Testing

@Suite struct First {
    @Test("Ends") func ends() async throws {
        try await Task.sleep(for: .milliseconds(250))
        abort()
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
    const reason = { _tag: 'Refused', detail: 'a test process ended during attempt 1', findings: ['LoopsTests/First/ends()'] };

    await expect(workspace.capture(() => runExecutor({ commands, checks, results: ['results/Loops'] }, context))).rejects.toHaveProperty('errors', expect.arrayContaining([expect.objectContaining({ reason })]));

    const cases = (attempt: number) => {
        const bundle = join(workspace.root, 'results/Loops', `${attempt}.xcresult`);
        const { testNodes } = decodeTests(execFileSync(...workspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'tests', '--path', bundle, '--compact'], { encoding: 'utf-8' })));
        return Traversal.from(testNodes, (node) => node.children ?? [])
            .filter(({ nodeType }) => nodeType === 'Test Case')
            .map(({ nodeIdentifier, result }) => [nodeIdentifier, result]);
    };

    expect(cases(1)).toContainEqual(['First/ends()', 'Failed']);

    const recovered = cases(2);

    expect(recovered).toHaveLength(2);
    expect(recovered).toContainEqual(['Second/ends()', 'Passed']);
    expect(recovered).toContainEqual(['Second/two(_:)', 'Passed']);
});
