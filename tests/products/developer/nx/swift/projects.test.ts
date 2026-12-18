import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, realpathSync, symlinkSync, unlinkSync } from 'node:fs';
import { join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { executor } from '@rasm/nx/executor';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Formatter, Option, Order, Predicate, Record, Result, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/swift-workspace';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULES = ['Core', 'Loose', 'Middle', 'Tool'] as const;
const SHARED = '.config/shared.xcconfig';

// --- [MODELS] --------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String, DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);
const PlatformsMetadata = Schema.Struct({ platforms: Schema.Array(Schema.String) });
const decodeEntries = Schema.decodeUnknownSync(Schema.Array(executor.Step.Entry));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlatforms = (metadata: unknown) => Schema.decodeUnknownSync(PlatformsMetadata)(metadata).platforms;

const settings = (workspace: Workspace, argv: readonly string[]) => Schema.decodeSync(Settings)(execFileSync(...workspace.spawned('xcodebuild', ['-showBuildSettings', '-json', ...argv], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: workspace.root } })));

const compiledBy = (workspace: Workspace, folder: string) => Schema.decodeSync(Described)(execFileSync(...workspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' }))).targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('fixture', { scope: 'file' }, ({ fileWorkspace }, { onCleanup }) =>
    Effect.runPromise(
        Effect.gen(function* () {
            const temporary = Option.fromUndefinedOr(process.env['TMPDIR']);
            const scratch = join(fileWorkspace.root, 'tmp');
            mkdirSync(scratch, { recursive: true });
            Object.assign(process.env, { TMPDIR: scratch });
            onCleanup(() => {
                Option.match(temporary, { onNone: () => Reflect.deleteProperty(process.env, 'TMPDIR'), onSome: (at) => Object.assign(process.env, { TMPDIR: at }) });
                Fixture.unregisterLaunchServices(fileWorkspace.root);
            });
            vi.stubEnv('XCODE_XCCONFIG_FILE', join(fileWorkspace.root, SHARED));
            const graph = yield* Effect.promise(() =>
                fileWorkspace
                    .install(...Fixture.INSTALLED)
                    .write({ ...Fixture.PACKAGES, ...Fixture.XCODE, [SHARED]: 'SWIFT_TREAT_WARNINGS_AS_ERRORS = NO\n' })
                    .graph(swiftPlugin, { outputPath: 'dist' }),
            );
            vi.unstubAllEnvs();
            const fetched = ['packages/remote/Package.resolved', '.cache/swiftpm/packages/remote/.build/workspace-state.json', '.cache/swiftpm/packages/remote/.build/checkouts'].filter((at) => existsSync(join(fileWorkspace.root, at)));
            return { root: fileWorkspace.root, graph, workspace: fileWorkspace, fetched };
        }),
    ),
);

describe('SwiftPM packages as swift package describe reports them', () => {
    test('reads a package with a remote dependency and no resolved file without resolving or fetching it', ({ fixture: { graph, fetched } }) => {
        expect({ inferred: 'Remote' in graph.nodes, fetched }).toStrictEqual({ inferred: true, fetched: [] });
    });

    test('infers one project per package, the scheme building it naming and holding it, and one per module other than a test, held by a product or not, at the module folder', ({ fixture: { graph } }) => {
        expect(Record.collect(graph.nodes, (name, { data: { root } }) => `${name}@${root}`).toSorted()).toStrictEqual([
            'Consumer@packages/consumer',
            'Core@libs/Core',
            'Fixture-Package@Fixture.xcworkspace',
            'Kit@packages/kit/Sources/Kit',
            'KitPackage@packages/kit',
            'Loose@libs/Loose',
            'Middle@libs/Middle',
            'Probe@apps/Viewer/Probe',
            'Quoted@x; touch pwned/Sources/Quoted',
            'Remote@packages/remote',
            'Shell@x; touch pwned',
            'Signer@packages/signer',
            'Tool@apps/Tool',
            'Viewer@apps/Viewer',
        ]);
    });

    test('links each imported module once without an extra edge to its entire package', ({ fixture: { graph } }) => {
        expect({ Consumer: graph.dependencies['Consumer'], Middle: graph.dependencies['Middle'], Tool: graph.dependencies['Tool'] }).toStrictEqual({
            Consumer: [{ source: 'Consumer', target: 'Kit', type: 'implicit' }],
            Middle: [{ source: 'Middle', target: 'Core', type: 'implicit' }],
            Tool: [{ source: 'Tool', target: 'Middle', type: 'implicit' }],
        });
    });

    test('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', ({ fixture: { graph, workspace } }) => {
        const compiled = [...compiledBy(workspace, 'packages/consumer'), ...compiledBy(workspace, 'packages/kit')];
        const inputs = (graph.nodes['Consumer']?.data.targets?.['build']?.inputs ?? []).flatMap((input) => (Predicate.isString(input) ? [input.replace(/^\{workspaceRoot\}\//v, '')] : []));
        const covered = (file: string) => inputs.some((input) => matchesGlob(file, input));

        expect({ compiled: compiled.length, uncovered: compiled.filter((file) => !covered(file)), foreign: ['apps/Tool/main.swift', 'packages/signer/Sources/Signer/main.swift'].filter(covered) }).toStrictEqual({ compiled: 2, uncovered: [], foreign: [] });
    });

    test('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ fixture: { graph, workspace } }) => {
        const { products = [] } = await workspace.targetOptions(install.options, { graph, project: 'Signer', target: 'install' });
        const signer = graph.nodes['Signer']?.data;

        expect({
            product: products[0]?.product,
            entitled: products[0]?.sign.includes('packages/signer/Sources/Signer/Signer.entitlements'),
            packHashesPlist: signer?.targets?.['pack']?.inputs?.includes('{workspaceRoot}/packages/signer/Sources/Signer/Info.plist'),
            version: signer?.release?.version?.versionActionsOptions,
            tags: signer?.tags,
        }).toStrictEqual({ product: 'signer-cli', entitled: true, packHashesPlist: true, version: { manifest: 'Sources/Signer/Info.plist' }, tags: ['release'] });
    });
});

describe('Xcode projects and their shared schemes', () => {
    test('gives the folder of a Swift package and an Xcode project one project merging the targets of both under zero fabricated tags', async ({ fixture: { graph, workspace } }) => {
        const viewer = Option.getOrThrow(Record.get(graph.nodes, 'Viewer'));
        const { runs } = await workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'build' });

        expect({ technologies: viewer.data.metadata?.technologies?.toSorted(), platforms: readPlatforms(viewer.data.metadata), tags: viewer.data.tags, tools: runs.map(([tool]) => tool), hasCheck: 'check' in (viewer.data.targets ?? {}) }).toStrictEqual({
            technologies: ['swift', 'xcode'],
            platforms: ['darwin'],
            tags: ['release'],
            tools: ['swift', 'xcodebuild'],
            hasCheck: false,
        });
    });

    it('runs Xcode analysis for an app compiling native sources', async ({ workspace }) => {
        Fixture.modular(workspace, { 'apps/Viewer/Sources/Bridge.c': 'int bridge(void) { return 1; }\n' });
        const graph = await workspace.graph(swiftPlugin);
        const { runs } = await workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'check' });

        expect(runs.map(([tool, ...words]) => [tool, ...words.filter((word) => word === 'clean' || word === 'analyze')])).toStrictEqual([['xcodebuild', 'clean', 'analyze']]);
    });

    test('hashes each Info.plist and entitlements file xcodebuild resolves for the target in every configuration of its build', async ({ fixture: { root, graph, workspace } }) => {
        const { runs } = await workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'build' });
        const located = runs
            .filter(([tool]) => tool === 'xcodebuild')
            .flatMap(([, ...words]) => ['Debug', 'Release'].flatMap((configuration) => settings(workspace, words.with(words.indexOf('-configuration') + 1, configuration))))
            .flatMap(({ buildSettings: { SRCROOT, INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS } }) => [resolve(SRCROOT, INFOPLIST_FILE), resolve(SRCROOT, CODE_SIGN_ENTITLEMENTS)])
            .map((at) => join('{workspaceRoot}', relative(root, realpathSync(at))));
        const hashed = graph.nodes['Viewer']?.data.targets?.['build']?.inputs?.filter(Predicate.isString) ?? [];

        expect({ resolved: Array.dedupe(located).length, unhashed: Array.difference(located, hashed) }).toStrictEqual({ resolved: 3, unhashed: [] });
    });

    test('hashes the file XCODE_XCCONFIG_FILE names into every xcodebuild target, which applies it to each target it builds', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build'],
            ['Viewer', 'install'],
            ['Fixture-Package', 'build'],
            ['Fixture-Package', 'test'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.inputs?.includes(`{workspaceRoot}/${SHARED}`))).toStrictEqual([true, true, true, true]);
    });

    test('hashes the folder of each package target the products it links reach, and no other target or test target of that package', ({ fixture: { graph } }) => {
        const hashed = graph.nodes['Viewer']?.data.targets?.['build']?.inputs?.filter(Predicate.isString) ?? [];

        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashed.includes(join('{workspaceRoot}', folder, '**/*')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    test('builds the application its install command installs at /Applications/Viewer.app below its DSTROOT, as xcodebuild resolves that command', async ({ fixture: { graph, workspace } }) => {
        const { runs = [] } = await workspace.targetOptions(install.options, { graph, project: 'Viewer', target: 'install' });
        const [tool, ...words] = runs[0]?.run ?? [];

        expect({ invocations: runs.length, tool, landed: settings(workspace, words).map(({ buildSettings }) => join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME)) }).toStrictEqual({ invocations: 1, tool: 'xcodebuild', landed: ['/Applications/Viewer.app'] });
    });

    test('releases application whose Info.plist states no SUFeedURL through attach only, with no Sparkle feed to publish', ({ fixture: { graph } }) => {
        expect(Array.intersection(['attach', 'nx-release-publish'], Record.keys(graph.nodes['Viewer']?.data.targets ?? {}))).toStrictEqual(['attach']);
    });

    test('attaches pack outputs cleanly without keeping the .xcarchive beside them', ({ fixture: { graph } }) => {
        const tasks = createTaskGraph(graph, {}, ['Viewer'], ['attach'], 'release', {});
        const packReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' });
        const buildReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'build', configuration: 'release' });

        expect({ tasks: Record.keys(tasks.tasks).toSorted(), packReleaseOutputs, buildReleaseOutputs }).toStrictEqual({
            tasks: ['Viewer:attach:release', 'Viewer:build:release', 'Viewer:pack:release'],
            packReleaseOutputs: ['dist/packages/Viewer/*.dmg'],
            buildReleaseOutputs: ['.cache/swiftpm/apps/Viewer/.build/out/Products/Release/Probe', 'dist/archives/Viewer/Viewer.xcarchive'],
        });
    });
});

describe('a package a workspace scheme lists', () => {
    test('builds and tests the package through its workspace scheme in place of swift build and swift test, hashing the Package.resolved the workspace one links to', async ({ fixture: { graph, workspace } }) => {
        const targets = ['build', 'test'] as const;
        const [built, tested] = await Promise.all([workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'build' }), workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'test' })]);

        expect({
            compiled: Array.intersection([...targets], Record.keys(graph.nodes['Fixture-Package']?.data.targets ?? {})),
            actions: [...built.runs, ...tested.runs].map(([tool, action]) => [tool, action]),
            dependencies: createTaskGraph(graph, {}, ['Fixture-Package'], ['test'], undefined, {}).dependencies['Fixture-Package:test'],
            locked: targets.map((target) => graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs?.includes('{workspaceRoot}/Package.resolved')),
        }).toStrictEqual({
            compiled: targets,
            actions: [
                ['xcodebuild', 'build-for-testing'],
                ['xcodebuild', 'test-without-building'],
            ],
            dependencies: [{ id: 'Fixture-Package:build' }],
            locked: [true, true],
        });
    });

    test('runs the sync generator writing the scheme from SwiftPM before the build and test of the scheme, and before no task of an application scheme', ({ fixture: { root, graph } }) => {
        const synced = (project: string, target: string) => [...collectEnabledTaskSyncGeneratorsFromTaskGraph(createTaskGraph(graph, {}, [project], [target], undefined, {}), graph, readNxJson(root))];

        expect({ build: synced('Fixture-Package', 'build'), test: synced('Fixture-Package', 'test'), application: synced('Viewer', 'build') }).toStrictEqual({ build: ['@rasm/nx-swift:package-schemes'], test: ['@rasm/nx-swift:package-schemes'], application: [] });
    });

    test('rebuilds and tests the scheme when even an untested module changes', ({ fixture: { graph } }) => {
        const folders = MODULES.map((module) => `{workspaceRoot}/${graph.nodes[module]?.data.root}/**/*`);

        expect(['build', 'test'].map((target) => Array.difference(folders, (graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs ?? []).filter(Predicate.isString)))).toStrictEqual([[], []]);
    });

    test('gives an executable module its install, pack, attach, and clean targets, and a library module no target', ({ fixture: { graph } }) => {
        expect({ Tool: Record.keys(graph.nodes['Tool']?.data.targets ?? {}).toSorted(), Core: Record.keys(graph.nodes['Core']?.data.targets ?? {}) }).toStrictEqual({ Tool: ['attach', 'clean', 'install', 'pack'], Core: [] });
        expect(graph.nodes['Tool']?.data.targets?.['clean']?.executor).toBe('@rasm/nx:clean');
    });

    test('places the package in one project named after the scheme building it at the workspace folder with zero fabricated tags and merged upgrade and clean', ({ fixture: { graph } }) => {
        const scheme = graph.nodes['Fixture-Package']?.data;

        expect({
            root: scheme?.root,
            tags: scheme?.tags,
            metadata: { technologies: scheme?.metadata?.technologies?.toSorted(), platforms: readPlatforms(scheme?.metadata) },
            owned: Array.intersection(['upgrade', 'clean'], Record.keys(scheme?.targets ?? {})).toSorted(),
            edges: (graph.dependencies['Fixture-Package'] ?? []).toSorted((left, right) => Order.String(left.target, right.target)),
            manifest: (['build', 'test'] as const).map((target) => Array.intersection(['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved'], (scheme?.targets?.[target]?.inputs ?? []).filter(Predicate.isString))),
            rooted: Record.keys(Record.filter(graph.nodes, ({ data: { root } }) => root === '.')),
        }).toStrictEqual({
            root: 'Fixture.xcworkspace',
            tags: [],
            metadata: { technologies: ['swift', 'xcode'], platforms: ['darwin'] },
            owned: ['clean', 'upgrade'],
            edges: MODULES.map((target) => ({ source: 'Fixture-Package', target, type: 'implicit' })),
            manifest: Array.makeBy(2, () => ['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved']),
            rooted: [],
        });
    });

    test('merges the SwiftPM and Xcode upgrade steps on Fixture-Package without self-dependence, then cleans the package and the workspace once, as Viewer resolves through Fixture-Package', async ({ fixture: { graph, workspace } }) => {
        const [{ commands, cacheCommands = [] }, viewer] = await Promise.all([workspace.targetOptions(upgrade.options, { graph, project: 'Fixture-Package', target: 'upgrade' }), workspace.targetOptions(upgrade.options, { graph, project: 'Viewer', target: 'upgrade' })]);

        expect({ viewer: viewer.commands, dependsOn: graph.nodes['Fixture-Package']?.data.targets?.['upgrade']?.dependsOn ?? [], commands, cleans: decodeEntries(cacheCommands).map((entry) => ('command' in entry ? entry.command.slice(0, 2) : [entry.executor])) }).toMatchObject({
            viewer: [{ executor: '@rasm/nx-swift:upgrade', options: { packages: ['apps/Viewer'], requirements: [] } }],
            dependsOn: [],
            commands: [
                { executor: '@rasm/nx-swift:upgrade', options: { packages: ['.'], requirements: [] } },
                { executor: '@rasm/nx-swift:upgrade', options: { containers: [{ seed: 'Package.resolved' }] } },
            ],
            cleans: [
                ['swift', 'package'],
                ['xcodebuild', 'clean'],
            ],
        });
    });
});

describe('the graph as a whole', () => {
    test('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ fixture: { graph, root } }) => {
        expect({ unportable: Workspace.unportable(graph), machine: Formatter.formatJson(graph).includes(root) }).toStrictEqual({ unportable: [], machine: false });
    });
});

describe('ClangTarget, MetalShaderPlugin host tests, and standalone SwiftPM check inference', () => {
    it('routes native modules to their owning projects and checks C, Objective-C, C++, Objective-C++, and standalone headers with the Apple compiler context', async ({ workspace }) => {
        workspace.install(...Fixture.INSTALLED).write({
            'Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "Bridge",
    platforms: [.macOS(.v27)],
    targets: [
        .target(
            name: "Native",
            path: "Sources/Native",
            cSettings: [.define("NATIVE"), .unsafeFlags(["-std=c23"])],
            cxxSettings: [.unsafeFlags(["-std=c++26"])]
        ),
        .target(name: "StandardCpp"),
        .target(name: "Projection", dependencies: ["AliasABI", "NativeHeaders"], path: "Sources/Projection", exclude: ["include"]),
        .systemLibrary(name: "StandaloneABI", path: "Sources/Projection/include"),
        .systemLibrary(name: "AliasABI", path: "Adapters/StandaloneABI"),
        .systemLibrary(name: "NativeHeaders", path: "Adapters/NativeHeaders"),
    ],
    cLanguageStandard: .c2x,
    cxxLanguageStandard: .cxx20
)\n`,
            'Sources/Native/include/native.h': 'int native_value(void);\n',
            'Sources/Native/src/anchor.c': 'typedef int native_anchor;\n',
            'Sources/Native/src/bridge.m': 'int objc_value(void) { return 1; }\n',
            'Sources/Native/src/bridge.mm': 'int bridge_value() { return 1; }\n',
            'Sources/StandardCpp/include/standard.h': 'int standard_value(void);\n',
            'Sources/StandardCpp/standard.cpp': 'int standard_value() { return 1; }\n',
            'Sources/Projection/Projection.swift': 'public let projection = 1\n',
            'Sources/Projection/include/module.modulemap': 'module StandaloneABI { header "standalone.h" export * }\n',
            'Sources/Projection/include/standalone.h': 'int standalone_value(void);\n',
            'native/layout/CMakeLists.txt': 'project(actual-native LANGUAGES C)\n',
            'native/layout/module.modulemap': 'module NativeHeaders { header "native.h" export * }\n',
            'native/layout/native.h': 'int layout_value(void);\n',
            'native/layout/project.json': '{"name": "actual-native"}\n',
            'native/alternate/CMakeLists.txt': 'project(alternate-native LANGUAGES C)\n',
            'native/alternate/module.modulemap': 'module NativeHeaders { header "native.h" export * }\n',
            'native/alternate/native.h': 'int layout_value(void);\n',
            'native/alternate/project.json': '{"name": "alternate-native"}\n',
        });
        mkdirSync(join(workspace.root, 'Adapters'));
        symlinkSync('../Sources/Projection/include', join(workspace.root, 'Adapters/StandaloneABI'));
        symlinkSync('../native/layout', join(workspace.root, 'Adapters/NativeHeaders'));

        const graph = await workspace.graph(swiftPlugin);
        const checkTarget = graph.nodes['Native']?.data.targets?.['check'];
        const [checkOptions, fixOptions, headerOptions, cppOptions] = await Promise.all([
            workspace.targetOptions(run.options, { graph, project: 'Native', target: 'check' }),
            workspace.targetOptions(run.options, { graph, project: 'Native', target: 'fix' }),
            workspace.targetOptions(run.options, { graph, project: 'StandaloneABI', target: 'check' }),
            workspace.targetOptions(run.options, { graph, project: 'StandardCpp', target: 'check' }),
        ]);

        const sdkPath = execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf-8' }).trim();
        const resourceDir = execFileSync('xcrun', ['--sdk', 'macosx', 'clang', '-print-resource-dir'], { encoding: 'utf-8' }).trim();
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const { success } = await workspace.execute(run, { graph, project: 'Native', target: 'check' }, { dryRun: true });
        const logged = log.mock.calls.map((call) => String(call.at(-1)));
        log.mockRestore();

        expect({
            success,
            bridgeChecked: graph.nodes['Bridge']?.data.targets?.['check']?.dependsOn,
            hasSdkInput: checkTarget?.inputs?.some((entry) => typeof entry === 'object' && 'runtime' in entry && entry.runtime === 'xcrun --sdk macosx --show-sdk-build-version'),
            checkSdk: checkOptions.sdk,
            fixSdk: fixOptions.sdk,
            projectionDependencies: new Set(graph.dependencies['Projection']?.map(({ target }) => target)),
            projectionCheck: graph.nodes['Projection']?.data.targets?.['check'],
            swiftAdapter: graph.nodes['AliasABI'],
            cmakeAdapter: graph.nodes['NativeHeaders'],
            cmakeCheck: graph.nodes['actual-native']?.data.targets?.['check'],
            bridgeBuildInputs: graph.nodes['Bridge']?.data.targets?.['build']?.inputs?.filter((entry) => entry === '{workspaceRoot}/native/layout/**/*'),
            headers: headerOptions.checks,
            cppStandards: (cppOptions.checks ?? []).map((argv) => argv.filter((word) => word.startsWith('-std='))),
            checks: (checkOptions.checks ?? []).map((argv) => argv.filter((word) => !word.startsWith('--header-filter='))),
            dryRunHasSysroot: logged.length === 4 && logged.every((line) => line.includes(`-isysroot ${sdkPath}`)),
            dryRunHasResourceDir: logged.length === 4 && logged.every((line) => line.includes(`-resource-dir ${resourceDir}`)),
        }).toStrictEqual({
            success: true,
            bridgeChecked: ['build'],
            hasSdkInput: true,
            checkSdk: 'macosx',
            fixSdk: 'macosx',
            projectionDependencies: new Set(['StandaloneABI', 'actual-native']),
            projectionCheck: undefined,
            swiftAdapter: undefined,
            cmakeAdapter: undefined,
            cmakeCheck: undefined,
            bridgeBuildInputs: ['{workspaceRoot}/native/layout/**/*'],
            headers: [['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', 'Sources/Projection/include/standalone.h', '--', '-x', 'c-header', '-ISources/Projection/include', '-std=c2x', '-mmacosx-version-min=27.0']],
            cppStandards: [['-std=c++20'], ['-std=c2x']],
            checks: [
                ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', 'Sources/Native/src/anchor.c', '--', '-ISources/Native/include', '-DNATIVE', '-std=c23', '-mmacosx-version-min=27.0'],
                ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', 'Sources/Native/src/bridge.m', '--', '-fobjc-arc', '-fmodules', '-ISources/Native/include', '-DNATIVE', '-std=c23', '-mmacosx-version-min=27.0'],
                ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', 'Sources/Native/src/bridge.mm', '--', '-fobjc-arc', '-fmodules', '-fno-cxx-modules', '-ISources/Native/include', '-DNATIVE', '-std=c++26', '-mmacosx-version-min=27.0'],
                ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', 'Sources/Native/include/native.h', '--', '-x', 'c-header', '-ISources/Native/include', '-DNATIVE', '-std=c23', '-mmacosx-version-min=27.0'],
            ],
            dryRunHasSysroot: true,
            dryRunHasResourceDir: true,
        });

        const cmakeLink = join(workspace.root, 'Adapters/NativeHeaders');
        unlinkSync(cmakeLink);
        symlinkSync('../native/alternate', cmakeLink);
        const relinked = await workspace.graph(swiftPlugin);

        expect(new Set(relinked.dependencies['Projection']?.map(({ target }) => target))).toStrictEqual(new Set(['StandaloneABI', 'alternate-native']));
    });

    it('tracks MetalShaderPlugin build inputs, targetInputs, and Metal test-host metadata on SwiftPM targets', async ({ workspace }) => {
        workspace.install(...Fixture.INSTALLED).write({
            'tools/interface.cmake': 'file(SHA256 "${header}" digest)\n',
            'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
            'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
            'libs/swift/developer/MetalShaderPlugin/plugin.swift': 'import PackagePlugin\n@main struct MetalShaderPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
            'libs/swift/ui/Effects/Effects.swift': 'public let effects = 1\n',
            'suites/Effects/EffectsTests.swift': 'import Effects\n',
            'libs/swift/ui/Effects/Metal/demo.metal': '#include <metal_stdlib>\n',
            'libs/swift/ui/Effects/Metal/README.md': '# Notes\n',
            'Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "MetalSuite",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Effects", targets: ["Effects"])],
    targets: [
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/developer/MetalShaderPlugin"),
        .target(name: "Effects", dependencies: ["VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),
        .testTarget(name: "EffectsTests", dependencies: ["Effects"], path: "suites/Effects"),
    ]
)\n`,
            'Suite.xcworkspace/contents.xcworkspacedata': '<Workspace version="1.0"><FileRef location="group:"/></Workspace>\n',
            'Suite.xcworkspace/xcshareddata/xcschemes/MetalSuite-Package.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES">${Fixture.PACKAGED('Effects')}</BuildActionEntry></BuildActionEntries></BuildAction><TestAction buildConfiguration="Debug"><Testables><TestableReference>${Fixture.PACKAGED('EffectsTests')}</TestableReference></Testables></TestAction></Scheme>\n`,
        });

        const graph = await workspace.graph(swiftPlugin, { targetInputs: { 'libs/cpp/graphics/vector': ['tools/interface.cmake'] } });
        const [hashed, negated] = Array.partition(
            (graph.nodes['MetalSuite-Package']?.data.targets?.['build']?.inputs ?? []).filter(Predicate.isString).map((input) => input.replace('{workspaceRoot}/', '')),
            (input) => (input.startsWith('!') ? Result.fail(input.slice(1)) : Result.succeed(input)),
        );
        const covered = (file: string) => hashed.some((input) => matchesGlob(file, input)) && !negated.some((input) => matchesGlob(file, input));
        const effectsTests = graph.nodes['EffectsTests']?.data;

        expect({
            interfaceOwners: Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.['build']?.inputs?.includes('{workspaceRoot}/tools/interface.cmake') === true)),
            hashesExcludedShader: covered('libs/swift/ui/Effects/Metal/demo.metal'),
            hashesShaderNotes: covered('libs/swift/ui/Effects/Metal/README.md'),
            hasTestHost: 'test-host' in (effectsTests?.targets ?? {}),
        }).toStrictEqual({ interfaceOwners: ['MetalSuite-Package'], hashesExcludedShader: true, hashesShaderNotes: false, hasTestHost: true });
        expect(effectsTests?.metadata).toMatchObject({ host: 'metal' });
    });
});

describe('Swift benchmark package inference and gate configurations', () => {
    it('routes benchmark executables to timed and counted builds with separate scratch paths and committed baselines', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(Fixture.BENCHMARKS)
            .graph(swiftPlugin);
        const packaged = graph.nodes['swift-benchmarks']?.data;
        const suite = graph.nodes['CoreBenchmarks']?.data;
        const benchTarget = suite?.targets?.['bench'];
        const benchInputs = new Set((benchTarget?.inputs ?? []).filter(Predicate.isString));
        const options = (project: string, configuration?: string) => workspace.targetOptions(bench.options, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const [build, counted, gated, update, smoke, stacks, smoothness] = await Promise.all([
            workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build' }),
            workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build', configuration: 'counted' }),
            options('CoreBenchmarks'),
            options('CoreBenchmarks', 'update'),
            options('CoreBenchmarks', 'smoke'),
            options('CoreBenchmarks', 'stacks'),
            options('SmoothnessHost'),
        ]);
        const buildArgs = new Set(build.runs.flat());
        const countedArgs = new Set(counted.runs.flat());
        const host: unknown = suite?.metadata?.['host'];

        expect({
            suites: ['CoreBenchmarks', 'SmoothnessHost'].filter((name) => name in graph.nodes),
            packageTargets: ['check', 'install', 'pack', 'bench'].filter((name) => name in (packaged?.targets ?? {})),
            suiteTargets: Record.keys(suite?.targets ?? {}).toSorted(),
            companionTargets: Record.keys(graph.nodes['SmoothnessHost']?.data.targets ?? {}).toSorted(),
            releaseBuild: ['--configuration', 'release', '--product', 'CoreBenchmarks'].every((flag) => buildArgs.has(flag)) && !buildArgs.has('--traits'),
            countedBuild: ['--traits', 'AllocationCounting', '--product', 'CoreBenchmarks'].every((flag) => countedArgs.has(flag)) && countedArgs.values().some((flag) => flag.endsWith('.build-AllocationCounting')),
            suiteRoot: suite?.root,
            tags: suite?.tags,
            host,
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            configurationNames: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
            hasCoreSourceInput: benchInputs.has('{workspaceRoot}/packages/core/Sources/Core/**/*'),
            hasCoreEdge: (graph.dependencies['CoreBenchmarks'] ?? []).some(({ target, type }) => target === 'Core' && type === 'implicit'),
            hasSuiteEdge: (graph.dependencies['swift-benchmarks'] ?? []).some(({ target }) => target === 'CoreBenchmarks'),
            gated,
            update,
            smoke,
            stacks,
            smoothness,
        }).toMatchObject({
            suites: ['CoreBenchmarks', 'SmoothnessHost'],
            packageTargets: [],
            suiteTargets: ['bench', 'build'],
            companionTargets: ['bench', 'build'],
            releaseBuild: true,
            countedBuild: true,
            suiteRoot: `${Fixture.BENCHMARK_PACKAGE}/Benchmarks/CoreBenchmarks`,
            tags: ['bench:headless'],
            host: undefined,
            executor: '@rasm/nx-swift:bench',
            cache: undefined,
            parallelism: false,
            configurationNames: ['paired', 'smoke', 'stacks', 'update', 'update-force'],
            hasCoreSourceInput: true,
            hasCoreEdge: true,
            hasSuiteEdge: true,
            gated: { packagePath: Fixture.BENCHMARK_PACKAGE, target: 'CoreBenchmarks' },
            update: { packagePath: Fixture.BENCHMARK_PACKAGE, target: 'CoreBenchmarks', updateBaseline: true },
            smoke: { packagePath: Fixture.BENCHMARK_PACKAGE, target: 'CoreBenchmarks', mode: 'smoke' },
            stacks: { packagePath: Fixture.BENCHMARK_PACKAGE, target: 'CoreBenchmarks', mode: 'stacks' },
            smoothness: { packagePath: Fixture.BENCHMARK_PACKAGE, mode: 'executable', executable: 'SmoothnessHost' },
        });
    });
});
