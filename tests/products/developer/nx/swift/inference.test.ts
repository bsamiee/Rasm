import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, realpathSync, symlinkSync, unlinkSync } from 'node:fs';
import { join, matchesGlob, relative, resolve, sep } from 'node:path';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import swiftPlugin from '@rasm/nx-swift';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { upgrade } from '@rasm/nx-swift/executors/upgrade/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Option, Order, Predicate, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { filterUsingGlobPatterns } from 'nx/src/hasher/task-hasher';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULES = ['Core', 'Loose', 'Middle', 'Tool'] as const;
const SHARED = '.config/shared.xcconfig';

// --- [MODELS] --------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String, DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);
const PlatformsMetadata = Schema.Struct({ platforms: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlatforms = (metadata: unknown) => Schema.decodeUnknownSync(PlatformsMetadata)(metadata).platforms;

const settings = (workspace: Workspace, argv: readonly string[]) => Schema.decodeSync(Settings)(execFileSync(...workspace.spawned('xcodebuild', ['-showBuildSettings', '-json', ...argv], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: workspace.root } })));

const compiledBy = (workspace: Workspace, folder: string) => Schema.decodeSync(Described)(execFileSync(...workspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' }))).targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('fixture', { scope: 'file' }, ({ fileWorkspace }, { onCleanup }) =>
    Effect.runPromise(
        Effect.gen(function* () {
            const temporary = Option.fromUndefinedOr(env['TMPDIR']);
            const scratch = join(fileWorkspace.root, 'tmp');
            mkdirSync(scratch, { recursive: true });
            Object.assign(env, { TMPDIR: scratch });
            onCleanup(() => {
                Option.match(temporary, { onNone: () => delete env['TMPDIR'], onSome: (at) => Object.assign(env, { TMPDIR: at }) });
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

    test('records a local package dependency as static on its manifest and each module dependency SwiftPM reports as implicit', ({ fixture: { graph } }) => {
        expect({ Consumer: new Set(graph.dependencies['Consumer']), Middle: graph.dependencies['Middle'], Tool: graph.dependencies['Tool'] }).toStrictEqual({
            Consumer: new Set([
                { source: 'Consumer', target: 'KitPackage', type: 'static' },
                { source: 'Consumer', target: 'Kit', type: 'implicit' },
            ]),
            Middle: [{ source: 'Middle', target: 'Core', type: 'implicit' }],
            Tool: [{ source: 'Tool', target: 'Middle', type: 'implicit' }],
        });
    });

    test('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', ({ fixture: { graph, workspace } }) => {
        const compiled = [...compiledBy(workspace, 'packages/consumer'), ...compiledBy(workspace, 'packages/kit')];
        const inputs = (graph.nodes['Consumer']?.data.targets?.['build']?.inputs ?? []).flatMap((input) => (Predicate.isString(input) ? [input.replace(/^\{workspaceRoot\}\//u, '')] : []));
        const covered = (file: string) => inputs.some((input) => matchesGlob(file, input));

        expect({ compiled: compiled.length, uncovered: compiled.filter((file) => !covered(file)), foreign: ['apps/Tool/main.swift', 'packages/signer/Sources/Signer/main.swift'].filter(covered) }).toStrictEqual({ compiled: 2, uncovered: [], foreign: [] });
    });

    test('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ fixture: { graph } }) => {
        const { products = [] } = await Workspace.targetOptions(install.options, { graph, project: 'Signer', target: 'install' });
        const signer = graph.nodes['Signer']?.data;

        expect({
            product: products[0]?.product,
            entitled: products[0]?.sign.includes('packages/signer/Sources/Signer/Signer.entitlements'),
            packHashesPlist: signer?.targets?.['pack']?.inputs?.includes('{workspaceRoot}/packages/signer/Sources/Signer/Info.plist'),
            version: signer?.release?.version?.versionActionsOptions,
            tags: signer?.tags,
        }).toStrictEqual({
            product: 'signer-cli',
            entitled: true,
            packHashesPlist: true,
            version: { manifest: 'Sources/Signer/Info.plist' },
            tags: ['release'],
        });
    });
});

describe('Xcode projects and their shared schemes', () => {
    test('gives the folder of a Swift package and an Xcode project one project merging the targets of both under zero fabricated tags', async ({ fixture: { graph } }) => {
        const viewer = Option.getOrThrow(Record.get(graph.nodes, 'Viewer'));
        const { runs } = await Workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'build' });

        expect({
            technologies: viewer.data.metadata?.technologies?.toSorted(),
            platforms: readPlatforms(viewer.data.metadata),
            tags: viewer.data.tags,
            tools: runs.map(([tool]) => tool),
            hasCheck: 'check' in (viewer.data.targets ?? {}),
        }).toStrictEqual({
            technologies: ['swift', 'xcode'],
            platforms: ['darwin'],
            tags: ['release'],
            tools: ['swift', 'xcodebuild'],
            hasCheck: true,
        });
    });

    test('runs xcodebuild analyze in check', async ({ fixture: { graph } }) => {
        const [viewerCheck, packageCheck] = await Promise.all([Workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'check' }), Workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'check' })]);

        expect({
            viewer: viewerCheck.runs.map(([tool, action]) => `${tool} ${action}`),
            package: packageCheck.runs,
        }).toStrictEqual({
            viewer: ['xcodebuild analyze'],
            package: Fixture.invoked('analyze'),
        });
    });

    test('hashes each Info.plist and entitlements file xcodebuild resolves for the target in every configuration', ({ fixture: { root, graph, workspace } }) => {
        const located = ['Debug', 'Release']
            .flatMap((configuration) => settings(workspace, ['-project', 'apps/Viewer/Viewer.xcodeproj', '-configuration', configuration]))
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

    test('runs each target that calls xcodebuild into shared build folder only, and leaves SwiftPM targets free to run beside others', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build'],
            ['Viewer', 'install'],
            ['Viewer', 'pack'],
            ['Viewer', 'clean'],
            ['Fixture-Package', 'build'],
            ['Fixture-Package', 'test'],
            ['Fixture-Package', 'clean'],
            ['Signer', 'build'],
            ['Signer', 'pack'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.parallelism)).toStrictEqual([false, false, false, false, false, false, false, true, true]);
    });

    test('hashes the folder of each package target the products it links reach, and no other target or test target of that package', ({ fixture: { graph } }) => {
        const hashed = graph.nodes['Viewer']?.data.targets?.['build']?.inputs?.filter(Predicate.isString) ?? [];

        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashed.includes(join('{workspaceRoot}', folder, '**/*')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    test('archives the application its install command installs at /Applications/Viewer.app below its DSTROOT, as xcodebuild resolves that command', async ({ fixture: { graph, workspace } }) => {
        const { runs = [] } = await Workspace.targetOptions(install.options, { graph, project: 'Viewer', target: 'install' });
        const [tool, ...archive] = runs[0] ?? [];

        expect({ invocations: runs.length, tool, landed: settings(workspace, archive).map(({ buildSettings }) => join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME)) }).toStrictEqual({ invocations: 1, tool: 'xcodebuild', landed: ['/Applications/Viewer.app'] });
    });

    test('releases application whose Info.plist states no SUFeedURL through attach only, with no Sparkle feed to publish', ({ fixture: { graph } }) => {
        expect(Array.intersection(['attach', 'nx-release-publish'], Record.keys(graph.nodes['Viewer']?.data.targets ?? {}))).toStrictEqual(['attach']);
    });

    test('attaches pack outputs cleanly without keeping the .xcarchive beside them', ({ fixture: { graph } }) => {
        const tasks = Workspace.taskGraph({ graph, projects: ['Viewer'], targets: ['attach'], configuration: 'release' });
        const packReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' });
        const buildReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'build', configuration: 'release' });

        expect({
            tasks: Record.keys(tasks.tasks).toSorted(),
            packReleaseOutputs,
            buildReleaseOutputs,
        }).toStrictEqual({
            tasks: ['Viewer:attach:release', 'Viewer:build:release', 'Viewer:pack:release'],
            packReleaseOutputs: ['dist/packages/Viewer/*.dmg'],
            buildReleaseOutputs: ['.cache/swiftpm/apps/Viewer/.build/out/Products/Release/Probe', 'dist/archives/Viewer/Viewer.xcarchive'],
        });
    });
});

describe('a package a workspace scheme lists', () => {
    test('builds and tests the package through its workspace scheme in place of swift build and swift test, hashing the Package.resolved the workspace one links to', async ({ fixture: { graph } }) => {
        const targets = ['build', 'check', 'test'] as const;
        const [built, tested] = await Promise.all([Workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'build' }), Workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'test' })]);

        expect({
            compiled: Array.intersection([...targets], Record.keys(graph.nodes['Fixture-Package']?.data.targets ?? {})),
            runs: [built.runs, tested.runs],
            locked: targets.map((target) => graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs?.includes('{workspaceRoot}/Package.resolved')),
        }).toStrictEqual({ compiled: targets, runs: [Fixture.invoked('build'), Fixture.invoked('test')], locked: [true, true, true] });
    });

    test('runs the sync generator writing the scheme from SwiftPM before the build and test of the scheme, and before no task of an application scheme', ({ fixture: { root, graph } }) => {
        const synced = (project: string, target: string) => [...collectEnabledTaskSyncGeneratorsFromTaskGraph(Workspace.taskGraph({ graph, projects: [project], targets: [target] }), graph, readNxJson(root))];

        expect({ build: synced('Fixture-Package', 'build'), test: synced('Fixture-Package', 'test'), application: synced('Viewer', 'build') }).toStrictEqual({
            build: ['@rasm/nx-swift:package-schemes'],
            test: ['@rasm/nx-swift:package-schemes'],
            application: [],
        });
    });

    test('selects the build, check, and test of the scheme by the folder of every module an edit touches, a module no test target reaches included', ({ fixture: { graph } }) => {
        const folders = MODULES.map((module) => `{workspaceRoot}/${graph.nodes[module]?.data.root}/**/*`);

        expect(Record.fromIterableWith(['build', 'check', 'test'], (target) => [target, Array.intersection(folders, (graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs ?? []).filter(Predicate.isString))])).toStrictEqual({
            build: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            check: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            test: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
        });
    });

    test('gives an executable module its install, pack, attach, and clean targets, and a library module no target', ({ fixture: { graph } }) => {
        expect({ Tool: Record.keys(graph.nodes['Tool']?.data.targets ?? {}).toSorted(), Core: Record.keys(graph.nodes['Core']?.data.targets ?? {}) }).toStrictEqual({
            Tool: ['attach', 'clean', 'install', 'pack'],
            Core: [],
        });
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
            manifest: (['build', 'check', 'test'] as const).map((target) => Array.intersection(['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved'], (scheme?.targets?.[target]?.inputs ?? []).filter(Predicate.isString))),
            rooted: Record.keys(Record.filter(graph.nodes, ({ data: { root } }) => root === '.')),
        }).toStrictEqual({
            root: 'Fixture.xcworkspace',
            tags: [],
            metadata: { technologies: ['swift', 'xcode'], platforms: ['darwin'] },
            owned: ['clean', 'upgrade'],
            edges: MODULES.map((target) => ({ source: 'Fixture-Package', target, type: 'implicit' })),
            manifest: Array.makeBy(3, () => ['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved']),
            rooted: [],
        });
    });

    test('merges SwiftPM and Xcode upgrade on Fixture-Package without self-dependence and depends Viewer upgrade on Fixture-Package', async ({ fixture: { graph } }) => {
        const upgrades = Record.collect(graph.nodes, (name, { data }) => ({ name, dependsOn: data.targets?.['upgrade']?.dependsOn ?? [] })).filter(({ dependsOn }) => dependsOn.length > 0);
        const packageOptions = await Workspace.targetOptions(upgrade.options, { graph, project: 'Fixture-Package', target: 'upgrade' });

        expect({
            dependencies: Record.fromIterableWith(upgrades, ({ name, dependsOn }) => [name, dependsOn]),
            packages: packageOptions.packages,
            requirements: packageOptions.requirements,
            seeds: packageOptions.containers?.map(({ seed }) => seed),
        }).toStrictEqual({
            dependencies: {
                Viewer: [{ projects: ['Fixture-Package'], target: 'upgrade', params: 'forward' }],
            },
            packages: ['.'],
            requirements: [],
            seeds: ['Package.resolved'],
        });
    });
});

describe('the graph as a whole', () => {
    test('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ fixture: { graph, root } }) => {
        expect({ unportable: Workspace.unportable(graph), machine: Formatter.formatJson(graph).includes(root) }).toStrictEqual({ unportable: [], machine: false });
    });
});

describe('ClangTarget, Metal shader analysis, and standalone SwiftPM check inference', () => {
    it('checks a Metal unit when a shader it includes changes', ({ workspace }) => {
        const runner = fileURLToPath(new URL('metal.ts', import.meta.resolve('@rasm/nx-swift')));
        const config = fileURLToPath(new URL('../../../../../.config/metal.cfg', import.meta.url));
        const library = 'shaders/varying.metal';
        const unit = 'shaders/main.metal';
        const args = [runner, `--config=${config}`, '--header=shaders/**/*', '--', unit, library];
        const baseline = spawnSync(
            ...workspace
                .write({
                    [library]: '#include <metal_stdlib>\ninline auto shade_value() -> float { return 1.0F; }\n',
                    [unit]: '#include <metal_stdlib>\n#include "varying.metal"\n[[kernel]] void write_value(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = shade_value(); }\n',
                })
                .spawned(execPath, args, { encoding: 'utf-8' }),
        );
        const incremental = spawnSync(...workspace.write({ [library]: '#include <metal_stdlib>\ninline auto shade_value() -> metal::float2 { return metal::float2(1.0F); }\n' }).spawned(execPath, args, { encoding: 'utf-8', env: { NX_METAL_INPUTS: Formatter.formatJson([library]) } }));

        expect([baseline.status, incremental.status]).toStrictEqual([0, 1]);
        expect(incremental.stderr).toContain(`${unit}:3:`);
    });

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
            Workspace.targetOptions(run.options, { graph, project: 'Native', target: 'check' }),
            Workspace.targetOptions(run.options, { graph, project: 'Native', target: 'fix' }),
            Workspace.targetOptions(run.options, { graph, project: 'StandaloneABI', target: 'check' }),
            Workspace.targetOptions(run.options, { graph, project: 'StandardCpp', target: 'check' }),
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
            headers: headerOptions.runs,
            cppStandards: cppOptions.runs.map((argv) => argv.filter((word) => word.startsWith('-std='))),
            runs: checkOptions.runs.map((argv) => argv.filter((word) => !word.startsWith('--header-filter='))),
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
            runs: [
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

    it('analyzes Metal per owning library as separate commands of one analyze target and propagates shader inputs to workspace builds', async ({ workspace }) => {
        workspace.install(...Fixture.INSTALLED).write({
            '.config/metal.cfg': '-ffp-contract=off\n',
            'tools/interface.cmake': 'file(SHA256 "${header}" digest)\n',
            [SHARED]: 'MACOSX_DEPLOYMENT_TARGET = 27.1\n',
            'libs/cpp/graphics/shading/primitives.h': 'struct primitive { int x; };\n',
            'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
            'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
            'libs/cpp/graphics/vector/winding.metal': '#include <metal_stdlib>\n',
            'tests/shader.metal': '#include <metal_stdlib>\n',
            'libs/cpp/rhino/interactive/ignored.metal': '#include <metal_stdlib>\n',
            'libs/swift/graphics/ShaderLayout/include/compute/probe.h': 'struct launch { int n; };\n',
            'libs/swift/graphics/ShaderLayout/include/layout.h': 'struct layout { int x; };\n',
            'libs/swift/graphics/ShaderLayout/layout.c': '#include "layout.h"\n',
            'libs/swift/developer/MetalShaderPlugin/plugin.swift': 'import PackagePlugin\n@main struct MetalShaderPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
            'libs/swift/ui/Effects/Effects.swift': 'public let effects = 1\n',
            'libs/swift/ui/Effects/Metal/demo.metal': '#include <metal_stdlib>\n',
            'libs/swift/ui/Effects/Metal/surface.h': 'struct surface { int x; };\n',
            'libs/swift/ui/Effects/shaders.json': '{}\n',
            'Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "MetalSuite",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Effects", targets: ["Effects"])],
    targets: [
        .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", exclude: ["include/compute"], cSettings: [.headerSearchPath("../../../cpp/graphics/shading")]),
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/developer/MetalShaderPlugin"),
        .target(name: "Effects", dependencies: ["ShaderLayout", "VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["shaders.json", "Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),
    ]
)\n`,
            'apps/Viewer/Viewer.xcodeproj/project.xcproj': `{ "default-configuration": "Release", "configurations": [ "Debug", "Release" ], "localizations": { "development": "en", "supported": [ "Base" ] }, "files": [ { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Viewer.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] } ], "targets": [ { "name": "Viewer", "id": "A10000000000000000000002", "product": "Products/Viewer.app", "product-type": "application", "build-phases": [ "compile-sources" ] } ], "build-settings": { "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx" } }\n`,
            'apps/Viewer/Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForArchiving="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="Viewer.app" BlueprintName="Viewer" ReferencedContainer="container:Viewer.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
            'Suite.xcworkspace/contents.xcworkspacedata': '<Workspace version="1.0"><FileRef location="group:"/><FileRef location="group:apps/Viewer/Viewer.xcodeproj"/></Workspace>\n',
            'Suite.xcworkspace/xcshareddata/xcschemes/MetalSuite-Package.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES">${Fixture.PACKAGED('Effects')}</BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
        });

        vi.stubEnv('XCODE_XCCONFIG_FILE', join(workspace.root, SHARED));
        const graph = await workspace.graph(swiftPlugin, {
            targetInputs: { 'libs/cpp/graphics/vector': ['tools/interface.cmake'] },
            metalConfig: '.config/metal.cfg',
            metalIncludes: ['libs/cpp'],
            metalHeaders: ['libs/cpp/graphics/shading/**/*.h'],
            metalChecks: ['tests/**/*.metal', 'libs/swift/**/*.metal'],
        });
        vi.unstubAllEnvs();
        const [suiteCheck, viewerCheck, analysis] = await Promise.all([
            Workspace.targetOptions(run.options, { graph, project: 'MetalSuite-Package', target: 'check' }),
            Workspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'check' }),
            Workspace.targetOptions(runCommands.options, { graph, project: 'MetalSuite-Package', target: 'analyze' }),
        ]);
        const suite = graph.nodes['MetalSuite-Package']?.data.targets;
        const suiteCheckInputs = suite?.['check']?.inputs ?? [];
        const suiteBuildInputs = suite?.['build']?.inputs ?? [];
        const shaderFiles = [
            SHARED,
            'libs/cpp/graphics/shading/primitives.h',
            'libs/cpp/graphics/vector/winding.metal',
            'libs/cpp/rhino/interactive/ignored.metal',
            'tests/shader.metal',
            'libs/swift/graphics/ShaderLayout/include/layout.h',
            'libs/swift/graphics/ShaderLayout/include/compute/probe.h',
            'libs/swift/ui/Effects/Metal/demo.metal',
            'libs/swift/ui/Effects/Metal/surface.h',
            'libs/swift/ui/Effects/shaders.json',
        ].map((file) => ({ file, hash: file }));
        const hashed = (inputs: readonly unknown[]) =>
            filterUsingGlobPatterns(
                'Suite.xcworkspace',
                shaderFiles,
                inputs.flatMap((input) => (Predicate.isString(input) ? [input.replace(/^(?<negation>!?)\{workspaceRoot\}\//u, '$<negation>')] : [])),
            ).map(({ file }) => file);

        const runner = ['node', relative(workspace.root, fileURLToPath(new URL('metal.ts', import.meta.resolve('@rasm/nx-swift')))), '--config=.config/metal.cfg', '--trigger=nx.json', '--trigger=Package.swift'];

        expect({
            dependencies: suite?.['check']?.dependsOn,
            suiteRuns: suiteCheck.runs.filter(([cmd]) => cmd === 'xcrun'),
            analysisRuns: analysis.commands,
            parallel: analysis.parallel,
            range: suite?.['analyze']?.inputs?.filter((input) => Predicate.hasProperty(input, 'env')),
            analysisFiles: hashed(suite?.['analyze']?.inputs ?? []),
            interfaceOwners: Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.['build']?.inputs?.includes('{workspaceRoot}/tools/interface.cmake') === true)),
            viewerHasXcrunMetal: viewerCheck.runs.some(([cmd]) => cmd === 'xcrun'),
            suiteCheckFiles: hashed(suiteCheckInputs),
            suiteBuildFiles: hashed(suiteBuildInputs),
        }).toStrictEqual({
            dependencies: ['analyze'],
            suiteRuns: [],
            analysisFiles: shaderFiles.flatMap(({ file }) => (file !== SHARED && !file.endsWith('ignored.metal') && !file.endsWith('shaders.json') ? [file] : [])),
            parallel: true,
            range: ['NX_METAL_INPUTS', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'].map((name) => ({ env: name })),
            analysisRuns: [
                [
                    ...runner,
                    '--include=libs/swift/ui/Effects/Metal',
                    '--include=libs/swift/graphics/ShaderLayout/include',
                    '--include=libs/cpp/graphics/vector',
                    '--include=libs/cpp/graphics/shading',
                    '--header=libs/swift/ui/Effects/Metal/**/*',
                    '--header=libs/swift/graphics/ShaderLayout/include/**/*',
                    '--header=libs/cpp/graphics/vector/**/*',
                    '--header=libs/cpp/graphics/shading/**/*',
                    '--',
                    'libs/cpp/graphics/vector/winding.metal',
                    'libs/swift/ui/Effects/Metal/demo.metal',
                ],
                [...runner, '--include=libs/cpp', '--header=libs/cpp/graphics/shading/**/*.h', '--header=tests/**/*', '--', 'tests/shader.metal'],
            ],
            interfaceOwners: ['MetalSuite-Package'],
            viewerHasXcrunMetal: false,
            suiteCheckFiles: shaderFiles.flatMap(({ file }) => (file !== 'libs/cpp/rhino/interactive/ignored.metal' && !file.endsWith('shaders.json') ? [file] : [])),
            suiteBuildFiles: shaderFiles.flatMap(({ file }) => (!file.startsWith('tests/') && file !== 'libs/cpp/rhino/interactive/ignored.metal' ? [file] : [])),
        });
    });
});
