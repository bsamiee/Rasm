import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { basename, join, relative, sep } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { installExecutor } from '@rasm/nx-swift/executors/install/executor';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Array, Formatter, Record, Schema } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';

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
    .extend('benchmarked', { scope: 'file' }, async ({ benchmarks }, { onCleanup }) => {
        const workspace = new Workspace();
        onCleanup(() => workspace[Symbol.dispose]());
        return { workspace, graph: await workspace.write(benchmarks).graph(swiftPlugin) };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('targets of SwiftPM products', () => {
    it('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ graph, fileWorkspace }) => {
        const { products = [] } = await fileWorkspace.targetOptions(installExecutor.options, { graph, project: 'Signer', target: 'install' });

        expect({ products: products.map(({ name, sign }) => ({ name, entitled: sign.includes('packages/signer/Sources/Signer/Signer.entitlements') })), release: graph.nodes['Signer']?.data.release?.version?.versionActionsOptions }).toStrictEqual({
            products: [{ name: 'signer-cli', entitled: true }],
            release: { manifest: 'Sources/Signer/Info.plist' },
        });
    });
});

describe('targets of Xcode applications', () => {
    it('installs the application at /Applications/Viewer.app below the DSTROOT its one xcodebuild invocation resolves', async ({ graph, fileWorkspace }) => {
        const { commands = [] } = await fileWorkspace.targetOptions(installExecutor.options, { graph, project: 'Viewer', target: 'install' });
        const [tool = '', ...words] = commands[0]?.command ?? [];

        expect({
            invocations: commands.length,
            landed: Schema.decodeSync(Settings)(execFileSync(...fileWorkspace.spawned(tool, ['-showBuildSettings', '-json', ...words], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: fileWorkspace.root } }))).map(({ buildSettings }) =>
                join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME),
            ),
        }).toStrictEqual({ invocations: 1, landed: ['/Applications/Viewer.app'] });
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
        const checked = await Promise.all(['Native', 'StandardCpp', 'StandaloneABI'].map((project) => workspace.targetOptions(runExecutor.options, { graph, project, target: 'check--swift' })));
        const calls = join(workspace.root, 'clang-tidy.txt');
        workspace.commands({ 'clang-tidy-cache': 'exec "$@"', 'clang-tidy': `printf '%s\\n' "$*" >> '${calls}'` });
        const { success } = await workspace.execute(runExecutor, { graph, project: 'Native', target: 'check--swift' });
        const located = readFileSync(calls, 'utf-8')
            .trimEnd()
            .split('\n')
            .map((call) => [/-isysroot (?<sdk>\S+)/v.exec(call)?.groups?.['sdk'], /-resource-dir (?<resources>\S+)/v.exec(call)?.groups?.['resources']]);

        expect({
            launchers: checked.flatMap(({ checks = [] }) => checks.map(([program]) => program)),
            flags: checked.flatMap(({ checks = [] }) => checks.map((argv) => argv.slice(argv.indexOf('--') - 1))),
            success,
            located: located.map((folders) => folders.map((folder) => folder !== undefined && existsSync(folder))),
        }).toStrictEqual({
            launchers: ['clang-tidy-cache', 'clang-tidy-cache', 'clang-tidy', 'clang-tidy', 'clang-tidy', 'clang-tidy-cache', 'clang-tidy-cache', 'clang-tidy-cache'],
            flags: [
                ['Sources/Native/src/anchor.c', '--', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0'],
                ['Sources/Native/include/native.h', '--', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0', '-x', 'c-header'],
                ['Sources/Native/src/bridge.m', '--', '-fobjc-arc', '-fmodules', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0', '-fmodule-name=Native'],
                ['Sources/Native/include/native.h', '--', '-fobjc-arc', '-fmodules', '-ISources/Native/include', '-DNATIVE', '-std=c2y', '-mmacosx-version-min=27.0', '-fmodule-name=Native', '-x', 'objective-c-header'],
                ['Sources/Native/src/bridge.mm', '--', '-fobjc-arc', '-fmodules', '-ISources/Native/include', '-DNATIVE', '-std=c++2d', '-mmacosx-version-min=27.0', '-fmodule-name=Native'],
                ['Sources/StandardCpp/include/standard.h', '--', '-ISources/StandardCpp/include', '-std=c2x', '-mmacosx-version-min=27.0', '-x', 'c-header'],
                ['Sources/StandardCpp/standard.cpp', '--', '-ISources/StandardCpp/include', '-std=c++2b', '-mmacosx-version-min=27.0'],
                ['Sources/Projection/include/standalone.h', '--', '-ISources/Projection/include', '-std=c2x', '-mmacosx-version-min=27.0', '-x', 'c-header'],
            ],
            success: true,
            located: Array.makeBy(5, () => [true, true]),
        });
    });

    it('routes suites linking Metal through the enabled host plans while leaving shader dependencies portable', async ({ workspace, swiftpm, scheme }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'Package.swift':
                        'let package = Package(name: "Shading", platforms: [.macOS(.v27)], targets: [.target(name: "Effects"), .target(name: "Plain"), .testTarget(name: "EffectsTests", dependencies: ["Effects"], linkerSettings: [.linkedFramework("Metal")]), .testTarget(name: "PlainTests", dependencies: ["Effects", "Plain"]), .testTarget(name: "VisionTests", linkerSettings: [.linkedFramework("Vision")])])\n',
                }),
                'Sources/Effects/Shaders/blur.metal': '#include <metal_stdlib>\n',
                'Sources/Effects/Effects.swift': 'public let effects = 1\n',
                'Sources/Plain/Plain.swift': 'public let plain = 1\n',
                'Tests/EffectsTests/EffectsTests.swift': 'import Effects\n',
                'Tests/PlainTests/PlainTests.swift': 'import Plain\n',
                'Tests/VisionTests/VisionTests.swift': 'import Vision\n',
            })
            .graph(swiftPlugin);

        expect(['EffectsTests', 'PlainTests'].map((project): { readonly hosted: boolean; readonly host: unknown } => ({ hosted: 'test-host' in (graph.nodes[project]?.data.targets ?? {}), host: graph.nodes[project]?.data.metadata?.['host'] }))).toStrictEqual([
            { hosted: true, host: 'metal' },
            { hosted: false, host: undefined },
        ]);

        const portable = await workspace.targetOptions(runExecutor.options, { graph, project: 'Shading', target: 'test' });

        expect(portable.commands[0]?.slice(-4)).toStrictEqual(['--skip', String.raw`^EffectsTests\.`, '--skip', String.raw`^VisionTests\.`]);
        expect(graph.nodes['Shading']?.data.targets?.['test']?.cache).toBe(true);
        expect(graph.nodes['EffectsTests']?.data.targets?.['test-host']?.cache).toBe(false);

        const target = (name: string) => ({ target: { containerPath: 'container:', identifier: name, name } });
        const device = target('EffectsTests');
        const plans = {
            Shading: [target('VisionTests'), { ...target('PlainTests'), enabled: false }, { ...device, enabled: false }],
            Portable: [target('PlainTests')],
            Focused: [{ ...device, selectedTests: ['Effects/render()'] }],
            Device: [device, { ...target('VisionTests'), skippedTests: ['Vision/slow()'] }],
            Disabled: [{ ...device, enabled: false }],
        };
        const planned = await workspace.write({ ...scheme('Shading.xcworkspace', 'Shading', { builds: ['Effects', 'Plain'], plans: Record.keys(plans) }), ...Record.mapEntries(plans, (testTargets, name) => [`${name}.xctestplan`, Formatter.formatJson({ testTargets })]) }).graph(swiftPlugin, { outputPath: 'dist' });
        const [build, vision, full, focused, primary, alternate] = await Promise.all([
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'Shading-Package', target: 'build-for-testing' }),
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'VisionTests', target: 'test-host' }),
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'EffectsTests', target: 'test-host' }),
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'EffectsTests', target: 'test-host', configuration: 'focused' }),
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'Shading-Package', target: 'test' }),
            workspace.targetOptions(runExecutor.options, { graph: planned, project: 'Shading-Package', target: 'test', configuration: 'portable' }),
        ]);
        const selection = (words: readonly string[]) => words.slice(words.indexOf('-testProductsPath') + 1).map((word, index) => (index === 0 ? basename(word) : word));

        expect({
            build: build.commands.map(selection),
            vision: vision.checks?.map(selection),
            full: full.checks?.map(selection),
            focused: focused.checks?.map(selection),
            configurations: Record.keys(planned.nodes['EffectsTests']?.data.targets?.['test-host']?.configurations ?? {}),
            portable: Record.keys(planned.nodes['Shading-Package']?.data.targets?.['test']?.configurations ?? {}),
            primary: [...primary.commands, ...(primary.checks ?? [])],
            primaryOutputs: Workspace.outputs({ graph: planned, project: 'Shading-Package', target: 'test' }),
            alternate: [...alternate.commands, ...(alternate.checks ?? [])].map(selection),
            output: Workspace.outputs({ graph: planned, project: 'EffectsTests', target: 'test-host' }),
        }).toStrictEqual({
            build: [
                ['Shading-Package-Shading.xctestproducts', '-testPlan', 'Shading'],
                ['Shading-Package-Focused.xctestproducts', '-testPlan', 'Focused'],
                ['Shading-Package-Device.xctestproducts', '-testPlan', 'Device'],
            ],
            vision: [['Shading-Package-Shading.xctestproducts', '-testPlan', 'Shading', '-only-testing:VisionTests']],
            full: [['Shading-Package-Device.xctestproducts', '-testPlan', 'Device', '-only-testing:EffectsTests']],
            focused: [['Shading-Package-Focused.xctestproducts', '-testPlan', 'Focused', '-only-testing:EffectsTests']],
            configurations: ['focused'],
            portable: ['portable'],
            primary: [],
            primaryOutputs: [],
            alternate: [
                ['Shading-Package-Portable.xctestproducts', '-testPlan', 'Portable'],
                ['Shading-Package-Portable.xctestproducts', '-testPlan', 'Portable'],
            ],
            output: ['dist/results/Shading-Package-Device-EffectsTests'],
        });
    });
});

describe('targets of benchmark packages', () => {
    it('checks the benchmark package and benches each executable with its imported modules', ({ benchmarked: { graph } }) => {
        expect({
            packaged: Array.intersection(['bench', 'check', 'install', 'pack'], Record.keys(graph.nodes['swift-benchmarks']?.data.targets ?? {})),
            suites: ['CoreBenchmarks', 'SmoothnessHost'].map((project) => Record.keys(graph.nodes[project]?.data.targets ?? {}).toSorted()),
            linked: [graph.dependencies['CoreBenchmarks']?.some(({ target }) => target === 'Core'), graph.dependencies['swift-benchmarks']?.some(({ target }) => target === 'CoreBenchmarks')],
            hashed: graph.nodes['CoreBenchmarks']?.data.targets?.['bench']?.inputs?.includes('{workspaceRoot}/packages/core/Sources/Core/**/*'),
        }).toStrictEqual({
            packaged: ['check'],
            suites: [
                ['bench', 'build'],
                ['bench', 'build'],
            ],
            linked: [true, true],
            hashed: true,
        });
    });
});
