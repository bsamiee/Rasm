import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { basename, join, relative, sep } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { installExecutor } from '@rasm/nx-swift/executors/install/executor';
import { packExecutor } from '@rasm/nx-swift/executors/pack/executor';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Record, Schema } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';
import { it } from '#/installed';

// --- [TYPES] ---------------------------------------------------------------------------

const Settings = Schema.Struct({ buildSettings: Schema.Struct({ DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [FIXTURES] ------------------------------------------------------------------------

const test = it.extend('graph', { scope: 'file' }, ({ fileWorkspace, signed }) => fileWorkspace.write(signed).graph(swiftPlugin, { outputPath: 'dist' }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('targets of SwiftPM products', () => {
    it('signs only staged copies and retains the installed executable and archive if the next signature fails', async ({ workspace, signed, home }) => {
        const graph = await workspace.write(signed).graph(swiftPlugin, { outputPath: 'dist' });
        const task = { graph, project: 'Signer' };
        const executable = '.cache/swiftpm/packages/signer/.build/out/Products/Release/signer-cli';
        const product = join(workspace.root, executable);
        const delivered = join(home, '.local/bin/signer-cli');
        const archive = join(workspace.root, 'dist/products/signer-cli/signer-cli.zip');
        workspace.write({ [executable]: 'unsigned' }).commands({
            swift: String.raw`case "$1" in build) printf "%s\n" "$*" >> build.log ;; esac`,
            codesign: String.raw`for file; do :; done
printf '%s\n' "$*" >> signing.log
printf ' signed' >> "$file"`,
        });

        await expect(workspace.execute(installExecutor, { ...task, target: 'install' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(delivered, 'utf-8')).toBe('unsigned signed');
        expect(readFileSync(product, 'utf-8')).toBe('unsigned');
        await expect(workspace.execute(packExecutor, { ...task, target: 'pack' })).resolves.toStrictEqual({ success: true });

        execFileSync(...workspace.spawned('ditto', ['-x', '-k', archive, join(home, 'unpacked')]));

        expect(readFileSync(join(home, 'unpacked/signer-cli'), 'utf-8')).toBe('unsigned signed');
        expect(readFileSync(product, 'utf-8')).toBe('unsigned');
        expect(graph.nodes['Signer']?.data.release?.version?.versionActionsOptions).toStrictEqual({ manifest: 'Sources/Signer/Info.plist' });

        const builds = readFileSync(join(workspace.root, 'build.log'), 'utf-8').trim().split('\n');

        expect(builds).toHaveLength(2);
        expect(builds.every((line) => /^build --package-path packages\/signer .+ --configuration release --product signer-cli$/v.test(line))).toBe(true);

        const signatures = readFileSync(join(workspace.root, 'signing.log'), 'utf-8').trim().split('\n');

        expect(signatures).toHaveLength(2);
        expect(signatures.every((line) => /--options runtime --entitlements packages\/signer\/Sources\/Signer\/Signer\.entitlements .+signer-cli$/v.test(line))).toBe(true);

        const published = readFileSync(archive);
        workspace.write({ [executable]: 'revision' }).commands({ codesign: 'exit 71' });
        const failure = { reason: { _tag: 'Exited', code: 71 } };

        await expect(workspace.execute(installExecutor, { ...task, target: 'install' })).rejects.toMatchObject(failure);
        await expect(workspace.execute(packExecutor, { ...task, target: 'pack' })).rejects.toMatchObject(failure);
        expect(readFileSync(product, 'utf-8')).toBe('revision');
        expect(readFileSync(delivered, 'utf-8')).toBe('unsigned signed');
        expect(readFileSync(archive)).toStrictEqual(published);
    });
});

describe('targets of Xcode applications', () => {
    test('installs the application at /Applications/Viewer.app below the DSTROOT its one xcodebuild invocation resolves', async ({ graph, fileWorkspace }) => {
        const { commands = [] } = await fileWorkspace.targetOptions(installExecutor.options, { graph, project: 'Viewer', target: 'install' });
        const [tool = '', ...words] = commands[0]?.command ?? [];

        expect({
            invocations: commands.length,
            landed: Schema.decodeSync(Settings)(execFileSync(...fileWorkspace.spawned(tool, ['-showBuildSettings', '-json', ...words], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: fileWorkspace.root } }))).map(({ buildSettings }) =>
                join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME),
            ),
        }).toStrictEqual({ invocations: 1, landed: ['/Applications/Viewer.app'] });
    });

    test('attaches the disk image of a release pack built from its archive, keeping the .xcarchive out of the attached files', ({ graph }) => {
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
        expect(graph.nodes['EffectsTests']?.data.targets?.['test-host']).toMatchObject({ cache: false, parallelism: false });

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

        const refresh = (plan: string, testTargets: readonly object[]) => workspace.write({ [`${plan}.xctestplan`]: Formatter.formatJson({ testTargets }) }).graph(swiftPlugin, { outputPath: 'dist' });
        const reduced = await refresh('Device', [{ ...device, enabled: false }, target('VisionTests')]);
        const promoted = await workspace.targetOptions(runExecutor.options, { graph: reduced, project: 'EffectsTests', target: 'test-host' });

        expect(promoted.checks?.map(selection)).toStrictEqual([['Shading-Package-Focused.xctestproducts', '-testPlan', 'Focused', '-only-testing:EffectsTests']]);
        expect(Record.keys(reduced.nodes['EffectsTests']?.data.targets?.['test-host']?.configurations ?? {})).toStrictEqual([]);

        const removed = await refresh('Focused', []);
        const remaining = await workspace.targetOptions(runExecutor.options, { graph: removed, project: 'Shading-Package', target: 'build-for-testing' });

        expect(removed.nodes).not.toHaveProperty('EffectsTests');
        expect(remaining.commands.map(selection)).toStrictEqual([
            ['Shading-Package-Shading.xctestproducts', '-testPlan', 'Shading'],
            ['Shading-Package-Device.xctestproducts', '-testPlan', 'Device'],
        ]);
    });
});

describe('targets of benchmark packages', () => {
    it('checks the registration tests and gives each executable just its own workload and imported sources', async ({ workspace, benchmarks }) => {
        const graph = await workspace.write(benchmarks).graph(swiftPlugin);
        const root = 'tests/benchmarks/swift';
        const registrations = `${root}/Tests/BenchmarkSupportTests/MeasurementTests.swift`;
        const support = `${root}/Support/Measurement.swift`;
        const library = 'packages/core/Sources/Core/Core.swift';
        const plugin = 'packages/bench-plugin/Plugins/BenchmarkPlugin/Plugin.swift';
        const cpu = `${root}/Benchmarks/CoreBenchmarks/main.swift`;
        const data = `${root}/Benchmarks/DataBenchmarks/DataBenchmarks.swift`;
        const recording = `${root}/Benchmarks/DataBenchmarks/Fixtures/session.jsonl`;
        const recorder = `${root}/Benchmarks/DataBenchmarks/Fixtures/record-session.sh`;
        const metal = `${root}/Benchmarks/MetalBenchmarks/MetalBenchmarks.swift`;
        const companion = `${root}/Sources/SmoothnessHost/main.swift`;
        const sources = [registrations, support, library, plugin, cpu, data, recording, metal, companion];
        const inputs = (project: string, target: string) => workspace.planned({ graph, project, target }).then(({ files }) => [...sources, recorder].filter((file) => files.includes(file)));

        expect(Array.intersection(['bench', 'build', 'check', 'install', 'pack', 'test'], Record.keys(graph.nodes['swift-benchmarks']?.data.targets ?? {}))).toStrictEqual(['check', 'test']);
        expect(graph.dependencies['swift-benchmarks']?.map(({ target }) => target)).toContain('CoreBenchmarks');
        expect(graph.dependencies['CoreBenchmarks']?.map(({ target }) => target).toSorted()).toStrictEqual(['BenchmarkPlugin', 'BenchmarkSupport', 'Core']);
        await expect(inputs('swift-benchmarks', 'check--swift')).resolves.toStrictEqual(sources);
        await expect(inputs('swift-benchmarks', 'test')).resolves.toStrictEqual(sources);

        await Promise.all(
            [
                { project: 'CoreBenchmarks', host: undefined, expected: [support, library, plugin, cpu] },
                { project: 'DataBenchmarks', host: undefined, expected: [support, plugin, data, recording] },
                { project: 'MetalBenchmarks', host: 'metal', expected: [support, plugin, metal] },
                { project: 'SmoothnessHost', host: undefined, expected: [library, companion] },
            ].map(async ({ project, host, expected }) => {
                expect(graph.nodes[project]?.data.metadata?.['host']).toBe(host);
                expect(Record.keys(graph.nodes[project]?.data.targets ?? {}).toSorted()).toStrictEqual(['bench', 'build']);
                await expect(inputs(project, 'build')).resolves.toStrictEqual(expected);
                await expect(inputs(project, 'bench')).resolves.toStrictEqual(expected);
            }),
        );
    });
});
