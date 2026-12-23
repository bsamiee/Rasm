import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { basename, join, relative, sep } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { pack } from '@rasm/nx-swift/executors/pack/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Record, Schema, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [TYPES] ---------------------------------------------------------------------------

const Settings = Schema.Struct({ buildSettings: Schema.Struct({ DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);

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
    it('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ graph, fileWorkspace }) => {
        const { products = [] } = await fileWorkspace.targetOptions(install.options, { graph, project: 'Signer', target: 'install' });

        expect({ products: products.map(({ product, sign }) => ({ product, entitled: sign.includes('packages/signer/Sources/Signer/Signer.entitlements') })), release: graph.nodes['Signer']?.data.release?.version?.versionActionsOptions }).toStrictEqual({
            products: [{ product: 'signer-cli', entitled: true }],
            release: { manifest: 'Sources/Signer/Info.plist' },
        });
    });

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
    it('installs the application at /Applications/Viewer.app below the DSTROOT its one xcodebuild invocation resolves', async ({ graph, fileWorkspace }) => {
        const { runs = [] } = await fileWorkspace.targetOptions(install.options, { graph, project: 'Viewer', target: 'install' });
        const [tool = '', ...words] = runs[0]?.run ?? [];

        expect({
            invocations: runs.length,
            landed: Schema.decodeSync(Settings)(execFileSync(...fileWorkspace.spawned(tool, ['-showBuildSettings', '-json', ...words], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: fileWorkspace.root } }))).map(({ buildSettings }) =>
                join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME),
            ),
        }).toStrictEqual({ invocations: 1, landed: ['/Applications/Viewer.app'] });
    });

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

    it('attaches the disk image of a release pack built from its archive, keeping the .xcarchive out of the attached files', ({ graph }) => {
        expect({
            tasks: Record.keys(createTaskGraph(graph, {}, ['Viewer'], ['attach'], 'release', {}).tasks).toSorted(),
            pack: Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' }),
            archive: Workspace.outputs({ graph, project: 'Viewer', target: 'archive' }),
            build: Workspace.outputs({ graph, project: 'Viewer', target: 'build', configuration: 'release' }),
        }).toStrictEqual({
            tasks: ['Viewer:archive', 'Viewer:attach:release', 'Viewer:pack:release'],
            pack: ['dist/packages/Viewer/*.dmg'],
            archive: ['dist/archives/Viewer/Viewer.xcarchive'],
            build: ['Probe', 'Probe.dSYM', '*.bundle', '*.framework'].map((product) => `.cache/swiftpm/apps/Viewer/.build/out/Products/Release/${product}`),
        });
    });
});

describe('targets of a package a workspace scheme builds', () => {
    it('lets Xcode build and test a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
        const stated = await Promise.all(['build', 'build-for-testing', 'test'].map((target) => fileWorkspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target })));

        expect({ actions: stated.flatMap(({ runs, checks = [] }) => [...runs, ...checks]).map((argv) => argv.slice(0, 2)), dependencies: createTaskGraph(graph, {}, ['Fixture-Package'], ['test'], undefined, {}).dependencies['Fixture-Package:test']?.map(({ id }) => id) }).toStrictEqual({
            actions: [
                ['xcodebuild', 'build'],
                ['xcodebuild', 'build-for-testing'],
                ['xcodebuild', 'test-without-building'],
            ],
            dependencies: ['Fixture-Package:build-for-testing'],
        });
    });

    it.for([
        { project: 'Fixture-Package', target: 'build', generators: ['@rasm/nx-swift:package-schemes'] },
        { project: 'Fixture-Package', target: 'test', generators: ['@rasm/nx-swift:package-schemes'] },
        { project: 'Viewer', target: 'build', generators: [] },
    ])('runs $generators before $project:$target', ({ project, target, generators }, { graph, fileWorkspace }) => {
        expect([...collectEnabledTaskSyncGeneratorsFromTaskGraph(createTaskGraph(graph, {}, [project], [target], undefined, {}), graph, readNxJson(fileWorkspace.root))]).toStrictEqual(generators);
    });

    it('upgrades the package and the application resolving through it in one target of the scheme, leaving every build in place', async ({ graph, fileWorkspace }) => {
        const [{ commands, cacheCommands }, viewer] = await Promise.all([fileWorkspace.targetOptions(upgrade.options, { graph, project: 'Fixture-Package', target: 'upgrade' }), fileWorkspace.targetOptions(upgrade.options, { graph, project: 'Viewer', target: 'upgrade' })]);

        expect({ viewer: viewer.commands, dependsOn: graph.nodes['Fixture-Package']?.data.targets?.['upgrade']?.dependsOn ?? [], commands, cacheCommands }).toMatchObject({
            viewer: [{ executor: '@rasm/nx-swift:upgrade', options: { packages: ['apps/Viewer'], requirements: [] } }],
            dependsOn: [],
            commands: [
                { executor: '@rasm/nx-swift:upgrade', options: { packages: ['.'], requirements: [] } },
                { executor: '@rasm/nx-swift:upgrade', options: { containers: [{ seed: 'Package.resolved' }] } },
            ],
            cacheCommands: [],
        });
    });

    it.for([
        { configuration: 'asan', built: ['Fixture-Package-asan.xctestproducts', '-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tested: ['Fixture-Package-asan.xctestproducts', '-testPlan', 'Fixture'], results: ['dist/results/Fixture-Package-Fixture-asan.xcresult'] },
        { configuration: 'tsan', built: ['Fixture-Package-tsan.xctestproducts', '-enableThreadSanitizer', 'YES'], tested: ['Fixture-Package-tsan.xctestproducts', '-testPlan', 'Fixture'], results: ['dist/results/Fixture-Package-Fixture-tsan.xcresult'] },
        { configuration: 'performance', built: ['Fixture-Package.xctestproducts'], tested: ['Fixture-Package.xctestproducts', '-testPlan', 'Performance'], results: ['dist/results/Fixture-Package-Performance.xcresult'] },
    ])('tests the $configuration configuration through its own plan and sanitizers from the products its instrumentation built into its own result bundle', async ({ configuration, built, tested, results }, { planned: { graph, workspace } }) => {
        const selected = Record.values(createTaskGraph(graph, {}, ['Fixture-Package'], ['test'], configuration, {}).tasks).map(Struct.get('target'));
        const [building, options] = await Promise.all(['build-for-testing', 'test'].map((target) => workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target, configuration: selected.find((task) => task.target === target)?.configuration })));

        const [products, plans] = [building?.runs ?? [], options?.checks ?? []].map((rows) => rows.map((words) => words.slice(words.indexOf('-testProductsPath') + 1).map((word, index) => (index === 0 ? basename(word) : word))));

        expect({ products, plans, results: options?.results }).toStrictEqual({ products: [built], plans: [tested], results });
    });
});

describe('targets of native and shader modules', () => {
    it('checks C, Objective-C, Objective-C++, C++, and standalone headers with the flags of their manifest, against the SDK clang reads', async ({ workspace, swiftpm }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'Package.swift':
                        'let package = Package(name: "Bridge", platforms: [.macOS(.v27)], targets: [.target(name: "Native", path: "Sources/Native", cSettings: [.define("NATIVE"), .unsafeFlags(["-std=c2y"])], cxxSettings: [.unsafeFlags(["-std=c++2d"])]), .target(name: "StandardCpp"), .systemLibrary(name: "StandaloneABI", path: "Sources/Projection/include")], cLanguageStandard: .c2x, cxxLanguageStandard: .cxx2b)\n',
                }),
                'Sources/Native/include/native.h': 'int native_value(void);\n',
                'Sources/Native/src/anchor.c': 'typedef int native_anchor;\n',
                'Sources/Native/src/bridge.m': 'int objc_value(void) { return 1; }\n',
                'Sources/Native/src/bridge.mm': 'int bridge_value() { return 1; }\n',
                'Sources/StandardCpp/include/standard.h': 'int standard_value(void);\n',
                'Sources/StandardCpp/standard.cpp': 'int standard_value() { return 1; }\n',
                'Sources/Projection/include/module.modulemap': 'module StandaloneABI { header "standalone.h" export * }\n',
                'Sources/Projection/include/standalone.h': 'int standalone_value(void);\n',
            })
            .graph(swiftPlugin);
        const checked = await Promise.all(['Native', 'StandardCpp', 'StandaloneABI'].map((project) => workspace.targetOptions(run.options, { graph, project, target: 'check--swift' })));
        const calls = join(workspace.root, 'clang-tidy.txt');
        workspace.commands({ 'clang-tidy': `printf '%s\\n' "$*" >> '${calls}'` });
        const { success } = await workspace.execute(run, { graph, project: 'Native', target: 'check--swift' });
        const located = readFileSync(calls, 'utf-8')
            .trimEnd()
            .split('\n')
            .map((call) => [/-isysroot (?<sdk>\S+)/v.exec(call)?.groups?.['sdk'], /-resource-dir (?<resources>\S+)/v.exec(call)?.groups?.['resources']]);

        expect({ flags: checked.flatMap(({ checks = [] }) => checks.map((argv) => argv.slice(argv.indexOf('--') - 1))), success, located: located.map((folders) => folders.map((folder) => folder !== undefined && existsSync(folder))) }).toStrictEqual({
            flags: [
                ['Sources/Native/src/anchor.c', '--', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0'],
                ['Sources/Native/src/bridge.m', '--', '-fobjc-arc', '-fmodules', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0'],
                ['Sources/Native/src/bridge.mm', '--', '-fobjc-arc', '-fmodules', '-fno-cxx-modules', '-ISources/Native/include', '-DNATIVE', '-std=c++2d', '-mmacosx-version-min=27.0'],
                ['Sources/Native/include/native.h', '--', '-x', 'c-header', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0'],
                expect.arrayContaining(['Sources/StandardCpp/standard.cpp', '-std=c++2b']),
                expect.arrayContaining(['Sources/StandardCpp/include/standard.h', '-std=c2x']),
                ['Sources/Projection/include/standalone.h', '--', '-x', 'c-header', '-ISources/Projection/include', '-std=c2x', '-mmacosx-version-min=27.0'],
            ],
            success: true,
            located: Array.makeBy(4, () => [true, true]),
        });
    });

    it('gives a test target linking Metal a test-host target on the Metal host, and one depending on a shader module alone none', async ({ workspace, swiftpm }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'Package.swift':
                        'let package = Package(name: "Shading", platforms: [.macOS(.v27)], targets: [.target(name: "Effects"), .target(name: "Plain"), .testTarget(name: "EffectsTests", dependencies: ["Effects"], linkerSettings: [.linkedFramework("Metal")]), .testTarget(name: "PlainTests", dependencies: ["Effects", "Plain"])])\n',
                }),
                'Sources/Effects/Shaders/blur.metal': '#include <metal_stdlib>\n',
                'Sources/Effects/Effects.swift': 'public let effects = 1\n',
                'Sources/Plain/Plain.swift': 'public let plain = 1\n',
                'Tests/EffectsTests/EffectsTests.swift': 'import Effects\n',
                'Tests/PlainTests/PlainTests.swift': 'import Plain\n',
            })
            .graph(swiftPlugin);

        expect(['EffectsTests', 'PlainTests'].map((project): { readonly hosted: boolean; readonly host: unknown } => ({ hosted: 'test-host' in (graph.nodes[project]?.data.targets ?? {}), host: graph.nodes[project]?.data.metadata?.['host'] }))).toStrictEqual([
            { hosted: true, host: 'metal' },
            { hosted: false, host: undefined },
        ]);

        const portable = await workspace.targetOptions(run.options, { graph, project: 'Shading', target: 'test' });

        expect(portable.runs[0]?.slice(-2)).toStrictEqual(['--skip', String.raw`^EffectsTests\.`]);
        expect(graph.nodes['Shading']?.data.targets?.['test']?.cache).toBe(true);
        expect(graph.nodes['EffectsTests']?.data.targets?.['test-host']?.cache).toBe(false);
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

    it('benches each executable of a benchmark package alone, linked to the modules it imports, and gives the package no bench, check, install, or pack target', ({ benchmarked: { graph } }) => {
        expect({
            packaged: Array.intersection(['bench', 'check', 'install', 'pack'], Record.keys(graph.nodes['swift-benchmarks']?.data.targets ?? {})),
            suites: ['CoreBenchmarks', 'SmoothnessHost'].map((project) => Record.keys(graph.nodes[project]?.data.targets ?? {}).toSorted()),
            linked: [graph.dependencies['CoreBenchmarks']?.some(({ target }) => target === 'Core'), graph.dependencies['swift-benchmarks']?.some(({ target }) => target === 'CoreBenchmarks')],
            hashed: graph.nodes['CoreBenchmarks']?.data.targets?.['bench']?.inputs?.includes('{workspaceRoot}/packages/core/Sources/Core/**/*'),
        }).toStrictEqual({
            packaged: [],
            suites: [
                ['bench', 'build'],
                ['bench', 'build'],
            ],
            linked: [true, true],
            hashed: true,
        });
    });
});
