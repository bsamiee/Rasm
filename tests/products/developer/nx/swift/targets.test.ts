import { basename } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { pack } from '@rasm/nx-swift/executors/pack/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect } from 'vitest';
import { test } from '@rasm/testing-nx/xcode-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test
    .extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm, plist }) =>
        fileWorkspace
            .write({
                ...xcode,
                ...swiftpm({ 'packages/signer/Package.swift': 'let package = Package(name: "Signer", products: [.executable(name: "signer-cli", targets: ["Signer"])], targets: [.executableTarget(name: "Signer", exclude: ["Info.plist", "Signer.entitlements"])])\n' }),
                'packages/signer/Sources/Signer/main.swift': 'print("signer")\n',
                'packages/signer/Sources/Signer/Info.plist': plist({ CFBundleShortVersionString: '1.0.0' }),
                'packages/signer/Sources/Signer/Signer.entitlements': plist({}),
            })
            .graph(swiftPlugin, { outputPath: 'dist' }),
    )
    .extend('planned', { scope: 'file' }, async ({ xcode, scheme }, { onCleanup }) => {
        const workspace = new Workspace();
        onCleanup(() => workspace[Symbol.dispose]());
        return {
            workspace,
            graph: await workspace
                .write({
                    ...xcode,
                    ...scheme('Fixture.xcworkspace', 'Fixture', { builds: ['Core', 'Middle', 'Loose', 'Tool'], plans: ['Fixture', 'Performance'], projects: ['apps/Viewer/Viewer.xcodeproj'] }),
                    ...Record.fromIterableWith(['Fixture', 'Performance'], (plan) => [
                        `${plan}.xctestplan`,
                        Formatter.formatJson({ configurations: [{ id: '8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4', name: 'Test Scheme Action', options: {} }], defaultOptions: {}, testTargets: [{ target: { containerPath: 'container:', identifier: 'CoreTests', name: 'CoreTests' } }], version: 1 }),
                    ]),
                })
                .graph(swiftPlugin, { outputPath: 'dist' }),
        };
    })
    .extend('benchmarked', { scope: 'file' }, async ({ benchmarks }, { onCleanup }) => {
        const workspace = new Workspace();
        onCleanup(() => workspace[Symbol.dispose]());
        return { workspace, graph: await workspace.write(benchmarks).graph(swiftPlugin) };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('targets of SwiftPM products', () => {
    it('gives an executable module its install, pack, attach, and clean targets, and a library module none', ({ graph }) => {
        expect(['Tool', 'Core'].map((project) => Record.keys(graph.nodes[project]?.data.targets ?? {}).toSorted())).toStrictEqual([['attach', 'clean', 'install', 'pack'], []]);
    });

    it('packs the executable of a Swift package and the application of an Xcode project sharing its folder through one target with disjoint outputs', async ({ workspace, xcode, swiftpm, plist }) => {
        const graph = await workspace
            .write({ ...xcode, ...swiftpm({ 'apps/Viewer/Package.swift': 'let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Viewer", path: "Probe")])\n' }), 'apps/Viewer/Probe/Info.plist': plist({ CFBundleShortVersionString: '1.0.0' }) })
            .graph(swiftPlugin, { outputPath: 'dist' });
        const [debug, release] = await Promise.all([workspace.targetOptions(pack.options, { graph, project: 'Viewer', target: 'pack' }), workspace.targetOptions(pack.options, { graph, project: 'Viewer', target: 'pack', configuration: 'release' })]);

        expect({
            packed: [(debug.products ?? []).map(({ executable }) => basename(executable)), (release.exports ?? []).map(({ archive }) => basename(archive))],
            written: [Workspace.outputs({ graph, project: 'Viewer', target: 'pack' }).toSorted(), Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' }).toSorted()],
        }).toStrictEqual({
            packed: [['Viewer'], ['Viewer.xcarchive']],
            written: [
                ['dist/packages/Viewer/*.zip', 'dist/products/Viewer/Viewer.zip'],
                ['dist/packages/Viewer/*.dmg', 'dist/products/Viewer/Viewer.zip'],
            ],
        });
    });
});

describe('targets of Xcode applications', () => {
    it.for([
        { case: 'compiles a native source', files: { 'apps/Viewer/Sources/Bridge.c': 'int bridge(void) { return 1; }\n' }, analyzed: [['xcodebuild', 'analyze']] },
        { case: 'compiles Swift alone', files: {}, analyzed: undefined },
    ])('runs Xcode analysis for an application only where it $case', async ({ files, analyzed }, { workspace, xcode }) => {
        const graph = await workspace.write({ ...xcode, ...files }).graph(swiftPlugin);
        const check = graph.nodes['Viewer']?.data.targets?.['check--xcode'] === undefined ? undefined : await workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'check--xcode' });

        expect(check?.runs.map((argv) => argv.slice(0, 2))).toStrictEqual(analyzed);
    });

    it.for([
        { case: 'no SUFeedURL', feed: undefined, targets: ['attach'] },
        { case: 'a SUFeedURL', feed: 'https://updates.example.com/Viewer/appcast.xml', targets: ['attach', 'nx-release-publish'] },
    ])('releases an application whose Info.plist states $case through $targets', async ({ feed, targets }, { workspace, xcode, plist }) => {
        const graph = await workspace.write({ ...xcode, 'apps/Viewer/Support/Info.plist': plist(feed === undefined ? {} : { SUFeedURL: feed }) }).graph(swiftPlugin, { outputPath: 'dist' });

        expect(Array.intersection(['attach', 'nx-release-publish'], Record.keys(graph.nodes['Viewer']?.data.targets ?? {}))).toStrictEqual(targets);
    });
});

describe('targets of a package a workspace scheme builds', () => {
    it('lets Xcode build and test a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
        const stated = await Promise.all(['build', 'test'].map((target) => fileWorkspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target })));

        expect(stated.flatMap(({ runs, checks = [] }) => [...runs, ...checks]).map((argv) => argv.slice(0, 2))).toStrictEqual([
            ['xcodebuild', 'build'],
            ['xcodebuild', 'build-for-testing'],
            ['xcodebuild', 'test-without-building'],
        ]);
    });

    it.for([
        { project: 'Fixture-Package', target: 'build', generators: ['@rasm/nx-swift:package-schemes'] },
        { project: 'Fixture-Package', target: 'test', generators: ['@rasm/nx-swift:package-schemes'] },
        { project: 'Viewer', target: 'build', generators: [] },
    ])('runs $generators before $project:$target', ({ project, target, generators }, { graph, fileWorkspace }) => {
        expect([...collectEnabledTaskSyncGeneratorsFromTaskGraph(createTaskGraph(graph, {}, [project], [target], undefined, {}), graph, readNxJson(fileWorkspace.root))]).toStrictEqual(generators);
    });

    it('upgrades the package and the application resolving through it in one target of the scheme, leaving every build in place', async ({ graph, fileWorkspace }) => {
        const [{ commands }, viewer] = await Promise.all([fileWorkspace.targetOptions(upgrade.options, { graph, project: 'Fixture-Package', target: 'upgrade' }), fileWorkspace.targetOptions(upgrade.options, { graph, project: 'Viewer', target: 'upgrade' })]);

        expect({ viewer: viewer.commands, dependsOn: graph.nodes['Fixture-Package']?.data.targets?.['upgrade']?.dependsOn ?? [], commands }).toMatchObject({
            viewer: [{ executor: '@rasm/nx-swift:upgrade', options: { packages: ['apps/Viewer'], requirements: [] } }],
            dependsOn: [],
            commands: [
                { executor: '@rasm/nx-swift:upgrade', options: { packages: ['.'], requirements: [] } },
                { executor: '@rasm/nx-swift:upgrade', options: { containers: [{ seed: 'Package.resolved' }] } },
            ],
        });
    });

    it.for([
        {
            configuration: 'asan',
            built: ['Fixture-Package-Fixture-asan.xctestproducts', '-testPlan', 'Fixture', '-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'],
            tested: ['Fixture-Package-Fixture-asan.xctestproducts', '-testPlan', 'Fixture', '-default-test-execution-time-allowance', '600'],
            results: ['dist/results/Fixture-Package-Fixture-asan.xcresult'],
        },
        { configuration: 'tsan', built: ['Fixture-Package-Fixture-tsan.xctestproducts', '-testPlan', 'Fixture', '-enableThreadSanitizer', 'YES'], tested: ['Fixture-Package-Fixture-tsan.xctestproducts', '-testPlan', 'Fixture', '-default-test-execution-time-allowance', '600'], results: ['dist/results/Fixture-Package-Fixture-tsan.xcresult'] },
        { configuration: 'performance', built: ['Fixture-Package-Performance.xctestproducts', '-testPlan', 'Performance'], tested: ['Fixture-Package-Performance.xctestproducts', '-testPlan', 'Performance'], results: ['dist/results/Fixture-Package-Performance.xcresult'] },
    ])('tests the $configuration configuration through its own plan and sanitizers from the products its instrumentation built into its own result bundle, giving an instrumented test more time than the plan does', async ({ configuration, built, tested, results }, { planned: { graph, workspace } }) => {
        const options = await workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'test', configuration });

        const [products, plans] = [options.runs, options.checks ?? []].map((rows) => rows.map((words) => words.slice(words.indexOf('-testProductsPath') + 1).map((word, index) => (index === 0 ? basename(word) : word))));

        expect({ products, plans, results: options.results }).toStrictEqual({ products: [built], plans: [tested], results });
    });
});

describe('targets of benchmark packages', () => {
    it('builds each benchmark executable in release with no allocation trait', async ({ benchmarked: { graph, workspace } }) => {
        const { runs } = await workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build' });
        const built = new Set(runs.flat());

        expect({ release: built.has('release'), traits: built.has('--traits'), product: built.has('CoreBenchmarks') }).toStrictEqual({ release: true, traits: false, product: true });
    });

    it.for([
        { project: 'CoreBenchmarks', configuration: undefined, options: { target: 'CoreBenchmarks' } },
        { project: 'CoreBenchmarks', configuration: 'stacks', options: { target: 'CoreBenchmarks', mode: 'stacks' } },
        { project: 'SmoothnessHost', configuration: undefined, options: { mode: 'executable', executable: 'SmoothnessHost' } },
    ])('benches $project under $configuration in the folder of its package', async ({ project, configuration, options }, { benchmarked: { graph, workspace } }) => {
        await expect(workspace.targetOptions(bench.options, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) })).resolves.toMatchObject({ packagePath: graph.nodes['swift-benchmarks']?.data.root, ...options });
    });
});
