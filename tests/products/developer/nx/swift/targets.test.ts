import { basename } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { benchExecutor } from '@rasm/nx-swift/executors/bench/executor';
import { packExecutor } from '@rasm/nx-swift/executors/pack/executor';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { upgradeExecutor } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Array, Formatter, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test
    .extend('graph', { scope: 'file' }, ({ fileWorkspace, signed }) => fileWorkspace.write(signed).graph(swiftPlugin, { outputPath: 'dist' }))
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
                        Formatter.formatJson({
                            configurations: [{ id: '8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4', name: 'Test Scheme Action', options: {} }],
                            defaultOptions: { codeCoverage: plan === 'Performance' },
                            testTargets: [{ target: { containerPath: 'container:', identifier: 'CoreTests', name: 'CoreTests' } }],
                            version: 1,
                        }),
                    ]),
                })
                .graph(swiftPlugin, { outputPath: 'dist', swiftlint: '.swiftlint.yml' }),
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
        const [debug, release] = await Promise.all([workspace.targetOptions(packExecutor.options, { graph, project: 'Viewer', target: 'pack' }), workspace.targetOptions(packExecutor.options, { graph, project: 'Viewer', target: 'pack', configuration: 'release' })]);

        expect({
            packed: [(debug.products ?? []).map(({ executable }) => basename(executable)), (release.archives ?? []).map(({ path }) => basename(path))],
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
        const check = graph.nodes['Viewer']?.data.targets?.['check--xcode'] === undefined ? undefined : await workspace.targetOptions(runExecutor.options, { graph, project: 'Viewer', target: 'check--xcode' });

        expect(check?.commands.map((argv) => argv.slice(0, 2))).toStrictEqual(analyzed);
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
        const options = await Promise.all(['build', 'test'].map((target) => fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Fixture-Package', target })));

        expect(options.flatMap(({ commands, checks = [] }) => [...commands, ...checks]).map((argv) => argv.slice(0, 2))).toStrictEqual([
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
        const [{ commands }, viewer] = await Promise.all([fileWorkspace.targetOptions(upgradeExecutor.options, { graph, project: 'Fixture-Package', target: 'upgrade' }), fileWorkspace.targetOptions(upgradeExecutor.options, { graph, project: 'Viewer', target: 'upgrade' })]);

        expect({ viewer: viewer.commands, dependsOn: graph.nodes['Fixture-Package']?.data.targets?.['upgrade']?.dependsOn ?? [], commands }).toMatchObject({
            viewer: [{ executor: '@rasm/nx-swift:upgrade', options: { packages: ['apps/Viewer'], requirements: [] } }],
            dependsOn: [],
            commands: [
                { executor: '@rasm/nx-swift:upgrade', options: { packages: ['.'], requirements: [] } },
                { executor: '@rasm/nx-swift:upgrade', options: { containers: [{ packageLock: 'Package.resolved' }] } },
            ],
        });
    });

    it('isolates coverage and sanitizers from the ordinary build and lifts only the sanitizer deadlines', async ({ planned: { graph, workspace } }) => {
        const task = { graph, project: 'Fixture-Package', target: 'test' };
        const options = await Promise.all([undefined, 'asan', 'tsan', 'performance'].map((configuration) => workspace.targetOptions(runExecutor.options, { ...task, configuration })));
        const build = await workspace.targetOptions(runExecutor.options, { ...task, target: 'build' });

        expect(options.map(({ timeLimit, compilerLog }) => [timeLimit, compilerLog])).toStrictEqual([
            [600, expect.stringMatching(/\/Logs\/Debug\.log$/v)],
            [null, null],
            [null, null],
            [600, null],
        ]);
        expect(options.flatMap(({ commands }) => commands.map((argv) => basename(argv[argv.indexOf('-derivedDataPath') + 1] ?? '')))).toStrictEqual(['DerivedData', 'DerivedData-asan', 'DerivedData-tsan', 'DerivedData-coverage']);
        expect(options.flatMap(({ commands }) => commands.map((argv) => argv.includes('DISABLE_STALE_FILE_REMOVAL=YES')))).toStrictEqual([true, true, true, true]);
        expect([...build.commands.flat(), ...options.flatMap(({ checks }) => checks?.flat() ?? [])]).not.toContain('DISABLE_STALE_FILE_REMOVAL=YES');
    });

    it.for([
        {
            configuration: 'asan',
            buildArguments: ['Fixture-Package-Fixture-asan.xctestproducts', '-testPlan', 'Fixture', '-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'],
            testArguments: ['Fixture-Package-Fixture-asan.xctestproducts', '-testPlan', 'Fixture', '-default-test-execution-time-allowance', '600'],
            results: ['dist/results/Fixture-Package-Fixture-asan'],
        },
        {
            configuration: 'tsan',
            buildArguments: ['Fixture-Package-Fixture-tsan.xctestproducts', '-testPlan', 'Fixture', '-enableThreadSanitizer', 'YES'],
            testArguments: ['Fixture-Package-Fixture-tsan.xctestproducts', '-testPlan', 'Fixture', '-default-test-execution-time-allowance', '600'],
            results: ['dist/results/Fixture-Package-Fixture-tsan'],
        },
        { configuration: 'performance', buildArguments: ['Fixture-Package-Performance.xctestproducts', '-testPlan', 'Performance'], testArguments: ['Fixture-Package-Performance.xctestproducts', '-testPlan', 'Performance'], results: ['dist/results/Fixture-Package-Performance'] },
    ])('builds and runs $configuration with matching products, selection and a dedicated result directory', async ({ configuration, buildArguments, testArguments, results }, { planned: { graph, workspace } }) => {
        const task = { graph, project: 'Fixture-Package', target: 'test', configuration };
        const options = await workspace.targetOptions(runExecutor.options, task);

        const [products, plans] = [options.commands, options.checks ?? []].map((rows) => rows.map((words) => words.slice(words.indexOf('-testProductsPath') + 1).map((word, index) => (index === 0 ? basename(word) : word))));

        expect({ products, plans, results: options.results, outputs: Workspace.outputs(task) }).toStrictEqual({ products: [buildArguments], plans: [testArguments], results, outputs: results });
    });
});

describe('targets of benchmark packages', () => {
    it('compiles every suite of a benchmark package to check it and runs its registration tests alone', async ({ benchmarked: { graph, workspace } }) => {
        const [check, run] = await Promise.all(['check', 'test'].map((target) => workspace.targetOptions(runExecutor.options, { graph, project: 'swift-benchmarks', target })));
        const words = [check, run].flatMap((options) => options?.commands ?? []);

        expect(words.map(([, action]) => action)).toStrictEqual(['build', 'test']);
        expect(words[0]).toContain('--build-tests');
        expect(words.flat()).not.toContain('--traits');
        expect(graph.nodes).not.toHaveProperty('BenchmarkSupportTests');
    });

    it.for(['CoreBenchmarks', 'SmoothnessHost'])('builds %s alone in release with no allocation trait', async (project, { benchmarked: { graph, workspace } }) => {
        const { commands } = await workspace.targetOptions(runExecutor.options, { graph, project, target: 'build' });
        const valueOf = (flag: string) => commands.flat().filter((_, index, words) => words[index - 1] === flag);

        expect(valueOf('--product')).toStrictEqual([project]);
        expect(valueOf('--configuration')).toStrictEqual(['release']);
        expect(valueOf('--traits')).toStrictEqual([]);
    });

    it.for([
        { project: 'CoreBenchmarks', configuration: undefined, options: { target: 'CoreBenchmarks' } },
        { project: 'CoreBenchmarks', configuration: 'stacks', options: { target: 'CoreBenchmarks', mode: 'stacks' } },
        { project: 'SmoothnessHost', configuration: undefined, options: { mode: 'executable', executable: 'SmoothnessHost' } },
    ])('benches $project under $configuration in the folder of its package', async ({ project, configuration, options }, { benchmarked: { graph, workspace } }) => {
        await expect(workspace.targetOptions(benchExecutor.options, { graph, project, target: 'bench', configuration })).resolves.toMatchObject({ packagePath: 'tests/benchmarks/swift', dynamicManifest: true, ...options });
    });
});
