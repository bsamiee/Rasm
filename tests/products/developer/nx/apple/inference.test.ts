import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync } from 'node:fs';
import { machine } from 'node:os';
import { basename, dirname, join, matchesGlob, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { createDependencies, createNodes } from '@rasm/nx-apple';
import { execute as installing } from '@rasm/nx-apple/executors/install';
import { execute as install } from '@rasm/nx-apple/executors/install-application';
import { execute as packing } from '@rasm/nx-apple/executors/package';
import { execute } from '@rasm/nx-apple/executors/run';
import { it as nx, outputs, targetOptions, taskGraph, unportable, type Workspace } from '@rasm/testing/nx';
import { Array, Effect, Function, Option, Predicate, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOOLS = '// swift-tools-version: 6.4\nimport PackageDescription\n\n';
const SHELL = 'x; touch pwned';
const PLIST = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n';
const VERSIONED = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.0.0</string></dict></plist>\n';
const REFERENCE = '<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="Viewer.app" BlueprintName="Viewer" ReferencedContainer="container:Viewer.xcodeproj"/>';
const PACKAGED = (target: string) => `<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="container:"/>`;
const PACKAGES = {
    'Package.swift': `${TOOLS}let package = Package(\n    name: "Fixture",\n    platforms: [.macOS(.v27)],\n    products: [.library(name: "Middle", targets: ["Middle"])],\n    targets: [\n        .target(name: "Core", path: "libs/Core"),\n        .target(name: "Middle", dependencies: ["Core"], path: "libs/Middle"),\n        .target(name: "Loose", path: "libs/Loose"),\n        .executableTarget(name: "Tool", dependencies: ["Middle"], path: "apps/Tool", exclude: ["Info.plist", "server"]),\n        .testTarget(name: "CoreTests", dependencies: ["Core"], path: "libs/tests/CoreTests"),\n    ]\n)\n`,
    'libs/Core/Core.swift': 'public func one() -> Int { 1 }\n',
    'libs/Middle/Middle.swift': 'import Core\n\npublic func two() -> Int { one() + 1 }\n',
    'libs/Loose/Loose.swift': 'public let loose = 0\n',
    'apps/Tool/main.swift': 'import Middle\n\nprint(two())\n',
    'apps/Tool/Info.plist': VERSIONED,
    'apps/Tool/server/main.ts': 'console.log("server");\n',
    'libs/tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n\n@Test func oneIsOne() { #expect(one() == 1) }\n',
    'packages/kit/Package.swift': `${TOOLS}let package = Package(name: "KitPackage", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit")])\n`,
    'packages/kit/Sources/Kit/Kit.swift': 'public let kit = "kit"\n',
    'packages/consumer/Package.swift': `${TOOLS}let package = Package(name: "Consumer", dependencies: [.package(path: "../kit")], targets: [.executableTarget(name: "Consumer", dependencies: [.product(name: "Kit", package: "kit")])])\n`,
    'packages/consumer/Sources/Consumer/main.swift': 'import Kit\nprint(kit)\n',
    'packages/remote/Package.swift': `${TOOLS}let package = Package(name: "Remote", dependencies: [.package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")], targets: [.executableTarget(name: "Remote", dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")])])\n`,
    'packages/remote/Sources/Remote/main.swift': 'print("remote")\n',
    'packages/signer/Package.swift': `${TOOLS}let package = Package(name: "Signer", products: [.executable(name: "signer-cli", targets: ["Signer"])], targets: [.executableTarget(name: "Signer", exclude: ["Info.plist", "Signer.entitlements"])])\n`,
    'packages/signer/Sources/Signer/main.swift': 'print("signer")\n',
    'packages/signer/Sources/Signer/Info.plist': VERSIONED,
    'packages/signer/Sources/Signer/Signer.entitlements': PLIST,
    [`${SHELL}/Package.swift`]: `${TOOLS}let package = Package(name: "Shell", products: [.library(name: "Quoted", targets: ["Quoted"])], targets: [.target(name: "Quoted")])\n`,
    [`${SHELL}/Sources/Quoted/Quoted.swift`]: 'public let quoted = 1\n',
};
const XCODE = {
    'apps/Viewer/Package.swift': `${TOOLS}let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Probe", path: "Probe")])\n`,
    'apps/Viewer/Probe/main.swift': 'print("probe")\n',
    'apps/Viewer/Viewer.xcodeproj/project.xcproj': `{
  "default-configuration": "Release",
  "configurations": [ { "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" } ],
  "localizations": { "development": "en", "supported": [ "Base" ] },
  "packages": [ { "kind": "local", "path": "../.." } ],
  "files": [
    { "kind": "folder", "path": "Sources", "target-membership": [ "Viewer" ] },
    { "kind": "group", "name": "Configs", "path": "Configs", "children": [ { "path": "Base.xcconfig" } ] },
    { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Viewer.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] },
  ],
  "targets": [
    {
      "name": "Viewer",
      "id": "A10000000000000000000002",
      "product": "Products/Viewer.app",
      "product-type": "application",
      "build-phases": [ "compile-sources", "frameworks", "resources" ],
      "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "example.fixture.viewer", "INFOPLIST_FILE": "$(SRCROOT)/Support/Info.plist" },
      "package-product-members": [ { "package": "..", "product-name": "Middle", "build-phase": { "build-phase": "frameworks" } } ],
    },
  ],
  "build-settings": { "ALWAYS_SEARCH_USER_PATHS": "NO", "CODE_SIGN_IDENTITY": "-", "CODE_SIGN_STYLE": "Manual", "GENERATE_INFOPLIST_FILE": "YES", "INFOPLIST_KEY_LSApplicationCategoryType": "public.app-category.developer-tools", "MACOSX_DEPLOYMENT_TARGET": "27.0", "MARKETING_VERSION": "0.1.0", "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx", "SWIFT_VERSION": "6.0" },
}
`,
    'apps/Viewer/Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7">\n    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">\n        <BuildActionEntries>\n            <BuildActionEntry buildForTesting="NO" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">\n                ${REFERENCE}\n            </BuildActionEntry>\n        </BuildActionEntries>\n    </BuildAction>\n    <LaunchAction buildConfiguration="Debug">\n        <BuildableProductRunnable runnableDebuggingMode="0">\n            ${REFERENCE}\n        </BuildableProductRunnable>\n    </LaunchAction>\n</Scheme>\n`,
    'apps/Viewer/Configs/Base.xcconfig': '#include "Signing.xcconfig"\nCODE_SIGN_ENTITLEMENTS[config=Release] = Support/$(TARGET_NAME)-$(CONFIGURATION).entitlements\n',
    'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements // development\n',
    'apps/Viewer/Support/Info.plist': PLIST,
    'apps/Viewer/Support/Viewer.entitlements': PLIST,
    'apps/Viewer/Support/Viewer-Release.entitlements': PLIST,
    'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n\n@main\nstruct ViewerApp: App {\n    var body: some Scene {\n        WindowGroup { Text("viewer") }\n    }\n}\n',
    'Fixture.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/><FileRef location="group:apps/Viewer/Viewer.xcodeproj"/></Workspace>\n',
    'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7">\n    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">\n        <BuildActionEntries>\n${['Core', 'Middle', 'Loose', 'Tool'].map((target) => `            <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">\n                ${PACKAGED(target)}\n            </BuildActionEntry>\n`).join('')}        </BuildActionEntries>\n    </BuildAction>\n    <TestAction buildConfiguration="Debug">\n        <Testables>\n            <TestableReference skipped="NO">\n                ${PACKAGED('CoreTests')}\n            </TestableReference>\n        </Testables>\n    </TestAction>\n</Scheme>\n`,
};
const PLAN = '{\n  "configurations": [ { "id": "8A3D0F1B-5EE1-4F75-A629-83045EAA2BD4", "name": "Test Scheme Action", "options": {} } ],\n  "defaultOptions": {},\n  "testTargets": [ { "target": { "containerPath": "container:", "identifier": "CoreTests", "name": "CoreTests" } } ],\n  "version": 1\n}\n';
const MODULES = ['Core', 'Loose', 'Middle', 'Tool'] as const;
const SHARED = '.config/shared.xcconfig';

// --- [MODELS] --------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String, DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const settings = (workspace: Workspace, argv: readonly string[]) => Effect.runSync(Schema.decodeEffect(Settings)(execFileSync(...workspace.spawned('xcodebuild', ['-showBuildSettings', '-json', ...argv], { encoding: 'utf-8' }, { CFFIXED_USER_HOME: workspace.root }))));

const invoked = (action: string) => [['xcodebuild', action, '-workspace', 'Fixture.xcworkspace', '-skipMacroValidation', '-skipPackagePluginValidation', '-onlyUsePackageVersionsFromResolvedFile', '-scheme', 'Fixture-Package', '-destination', `platform=macOS,arch=${machine()},variant=macos`]];

const compiledBy =
    (folder: string) =>
    ({ targets }: typeof Described.Type) =>
        targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source)));

const resolved = (path: string): string => (existsSync(path) ? realpathSync(path) : join(resolved(dirname(path)), basename(path)));

const modular = (workspace: Workspace, nested: Record.ReadonlyRecord<string, string>) => workspace.write({ '.gitignore': '.build\n', ...Record.filter(PACKAGES, (_, at) => !at.startsWith('packages/') && !at.startsWith(SHELL)), ...XCODE, ...nested });

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('fixture', { scope: 'file' }, async ({ fileWorkspace }, { onCleanup }) => {
    const [temporary, scratch] = [Option.fromUndefinedOr(env['TMPDIR']), join(fileWorkspace.root, 'tmp')];
    mkdirSync(scratch, { recursive: true });
    Object.assign(env, { TMPDIR: scratch });
    onCleanup(() => {
        Option.match(temporary, { onNone: () => delete env['TMPDIR'], onSome: (at) => Object.assign(env, { TMPDIR: at }) });
        const registered = readdirSync(fileWorkspace.root, { recursive: true, withFileTypes: true })
            .filter((entry) => entry.isFile() && entry.name === 'registered-launchservices.txt')
            .flatMap((entry) => readFileSync(join(entry.parentPath, entry.name), 'utf-8').split('\n').filter(Boolean).map(resolved));
        Array.match(Array.dedupe(registered), {
            onEmpty: Function.constVoid,
            onNonEmpty: (bundles) => execFileSync('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', ['-u', ...bundles]),
        });
    });
    vi.stubEnv('XCODE_XCCONFIG_FILE', join(fileWorkspace.root, SHARED));
    const graph = await fileWorkspace.write({ ...PACKAGES, ...XCODE, [SHARED]: 'SWIFT_TREAT_WARNINGS_AS_ERRORS = NO\n' }).graph({ createNodes, createDependencies }, { outputPath: 'dist' });
    vi.unstubAllEnvs();
    const fetched = ['packages/remote/Package.resolved', 'packages/remote/.build/workspace-state.json', 'packages/remote/.build/checkouts'].filter((at) => existsSync(join(fileWorkspace.root, at)));
    const described = await Effect.runPromise(Effect.forEach(['packages/consumer', 'packages/kit'], (folder) => Effect.map(Schema.decodeEffect(Described)(execFileSync(...fileWorkspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' }))), compiledBy(folder))));
    return { root: fileWorkspace.root, graph, workspace: fileWorkspace, fetched, compiled: described.flat() };
});

describe('SwiftPM packages as swift package describe reports them', () => {
    it('reads a package with a remote dependency and no resolved file without resolving or fetching it', ({ fixture: { graph, fetched } }) => {
        expect({ inferred: 'Remote' in graph.nodes, fetched }).toStrictEqual({ inferred: true, fetched: [] });
    });

    it('infers one project per package, the scheme building it naming and holding it, and one per module other than a test, held by a product or not, at the module folder', ({ fixture: { graph } }) => {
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

    it('records a local package dependency as static on its manifest and each module dependency SwiftPM reports as implicit', ({ fixture: { graph } }) => {
        expect({ Consumer: new Set(graph.dependencies['Consumer']), Middle: graph.dependencies['Middle'], Tool: graph.dependencies['Tool'] }).toStrictEqual({
            Consumer: new Set([
                { source: 'Consumer', target: 'KitPackage', type: 'static' },
                { source: 'Consumer', target: 'Kit', type: 'implicit' },
            ]),
            Middle: [{ source: 'Middle', target: 'Core', type: 'implicit' }],
            Tool: [{ source: 'Tool', target: 'Middle', type: 'implicit' }],
        });
    });

    it('links an executable module to the package node that owns a local product target with the package name', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'packages/provider/Package.swift': `${TOOLS}let package = Package(name: "Provider", products: [.library(name: "Shared", targets: ["Provider"])], targets: [.target(name: "Provider")])\n`,
                'packages/provider/Sources/Provider/Provider.swift': 'public let shared = 1\n',
                'packages/consumer/Package.swift': `${TOOLS}let package = Package(name: "Consumer", dependencies: [.package(path: "../provider")], targets: [.executableTarget(name: "Tool", dependencies: [.product(name: "Shared", package: "provider")])])\n`,
                'packages/consumer/Sources/Tool/main.swift': 'import Provider\nprint(shared)\n',
                'PackageOwner.xcworkspace/contents.xcworkspacedata': '<Workspace version="1.0"><FileRef location="group:packages/provider"/></Workspace>\n',
                'PackageOwner.xcworkspace/xcshareddata/xcschemes/Provider-Package.xcscheme': `<Scheme version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry>${PACKAGED('Provider').replace('container:', 'container:packages/provider')}</BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
            })
            .graph({ createNodes, createDependencies });

        expect(graph.dependencies['Tool']).toStrictEqual([{ source: 'Tool', target: 'Provider-Package', type: 'implicit' }]);
    });

    it('links each product to the package its reference names and hashes the sources of the local products it uses alone', async ({ workspace }) => {
        const product = 'Shared';
        const graph = await workspace
            .write({
                'packages/consumer/Package.swift': `${TOOLS}let package = Package(name: "Consumer", dependencies: [.package(name: "MyProvider", path: "../provider-one"), .package(path: "../provider-two"), .package(url: "https://example.org/remote", from: "1.0.0")], targets: [.target(name: "Tool", dependencies: [.product(name: "${product}", package: "MyProvider")]), .target(name: "RemoteTool", dependencies: [.product(name: "${product}", package: "remote")])])\n`,
                'packages/consumer/Sources/Tool/Tool.swift': 'import One\npublic let tool = 1\n',
                'packages/consumer/Sources/RemoteTool/RemoteTool.swift': 'public let tool = 2\n',
                'packages/provider-one/Package.swift': `${TOOLS}let package = Package(name: "ProviderOne", products: [.library(name: "${product}", targets: ["One"])], targets: [.target(name: "One")])\n`,
                'packages/provider-one/Sources/One/One.swift': 'public let one = 1\n',
                'packages/provider-two/Package.swift': `${TOOLS}let package = Package(name: "ProviderTwo", products: [.library(name: "${product}", targets: ["Two"])], targets: [.target(name: "Two")])\n`,
                'packages/provider-two/Sources/Two/Two.swift': 'public let two = 2\n',
            })
            .graph({ createNodes, createDependencies });
        const inputs = graph.nodes['Consumer']?.data.targets?.['build--swift-build']?.inputs ?? [];

        expect({ edges: [graph.dependencies['Tool'], graph.dependencies['RemoteTool']], sources: ['provider-one/Sources/One', 'provider-two/Sources/Two'].map((path) => inputs.includes(`{workspaceRoot}/packages/${path}/**/*`)) }).toStrictEqual({
            edges: [[{ source: 'Tool', target: 'One', type: 'implicit' }], []],
            sources: [true, false],
        });
    });

    it('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', ({ fixture: { graph, compiled } }) => {
        const inputs = (graph.nodes['Consumer']?.data.targets?.['build--swift-build']?.inputs ?? []).filter(Predicate.isString).map((input) => input.replace(/^\{workspaceRoot\}\//u, ''));
        const covered = (file: string) => inputs.some((input) => matchesGlob(file, input));

        expect({ compiled: compiled.length, uncovered: compiled.filter((file) => !covered(file)), foreign: ['apps/Tool/main.swift', 'packages/signer/Sources/Signer/main.swift'].filter(covered) }).toStrictEqual({ compiled: 2, uncovered: [], foreign: [] });
    });

    it('writes each declared output of build--swift-build where swift build puts the product, and nothing outside the package build folder', async ({ fixture: { graph, workspace } }) => {
        const before = workspace.files('tmp', 'packages/signer/.build');

        const { success } = await workspace.execute(execute, graph, 'Signer', 'build--swift-build');

        const declared = outputs(graph, 'Signer', 'build--swift-build');

        expect({ success, declared: declared.length, missing: declared.filter((output) => !existsSync(join(workspace.root, output))), files: workspace.files('tmp', 'packages/signer/.build') }).toStrictEqual({ success: true, declared: 1, missing: [], files: before });
    });

    it('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ fixture: { graph } }) => {
        const { product, sign } = await targetOptions(installing.options, graph, 'Signer', 'install--swift-package');
        const signer = graph.nodes['Signer']?.data;

        expect({ product, entitled: sign.includes('packages/signer/Sources/Signer/Signer.entitlements'), packHashesPlist: signer?.targets?.['pack--ditto']?.inputs?.includes('{workspaceRoot}/packages/signer/Sources/Signer/Info.plist'), version: signer?.release?.version?.versionActionsOptions }).toStrictEqual({
            product: 'signer-cli',
            entitled: true,
            packHashesPlist: true,
            version: { manifest: 'Sources/Signer/Info.plist' },
        });
    });
});

describe('Xcode projects and their shared schemes', () => {
    it('gives the folder of a Swift package and an Xcode project one project holding the targets of both', ({ fixture: { graph } }) => {
        const viewer = Option.getOrThrow(Record.get(graph.nodes, 'Viewer'));

        expect({ technologies: viewer.data.metadata?.technologies?.toSorted(), targets: Array.intersection(['build--swift-build', 'build--xcodebuild'], Record.keys(viewer.data.targets ?? {})) }).toStrictEqual({ technologies: ['swift', 'xcode'], targets: ['build--swift-build', 'build--xcodebuild'] });
    });

    it('packs the executable of a Swift package and the application of an Xcode project in one folder through one target', async ({ workspace }) => {
        const graph = await modular(workspace, {
            'apps/Viewer/Package.swift': `${TOOLS}let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Viewer", path: "Probe")])\n`,
            'apps/Viewer/Probe/Info.plist': VERSIONED,
        }).graph({ createNodes, createDependencies }, { outputPath: 'dist' });
        const { products, exports } = await targetOptions(packing.options, graph, 'Viewer', 'pack--ditto');

        expect({ executables: products?.map(({ executable }) => basename(executable)), archives: exports?.map(({ archive }) => basename(archive)), written: outputs(graph, 'Viewer', 'pack--ditto').toSorted() }).toStrictEqual({
            executables: ['Viewer'],
            archives: ['Viewer.xcarchive'],
            written: ['dist/Viewer/*.dmg', 'dist/Viewer/*.zip', 'dist/Viewer/Viewer.xcarchive', 'dist/Viewer/Viewer.zip'],
        });
    });

    it('hashes each Info.plist and entitlements file xcodebuild resolves for the target in every configuration', ({ fixture: { root, graph, workspace } }) => {
        const located = ['Debug', 'Release']
            .flatMap((configuration) => settings(workspace, ['-project', 'apps/Viewer/Viewer.xcodeproj', '-configuration', configuration]))
            .flatMap(({ buildSettings: { SRCROOT, INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS } }) => [resolve(SRCROOT, INFOPLIST_FILE), resolve(SRCROOT, CODE_SIGN_ENTITLEMENTS)])
            .map((at) => join('{workspaceRoot}', relative(root, realpathSync(at))));
        const hashed = graph.nodes['Viewer']?.data.targets?.['build--xcodebuild']?.inputs?.filter(Predicate.isString) ?? [];

        expect({ resolved: Array.dedupe(located).length, unhashed: Array.difference(located, hashed) }).toStrictEqual({ resolved: 3, unhashed: [] });
    });

    it('hashes the file XCODE_XCCONFIG_FILE names into every xcodebuild target, which applies it to each target it builds', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build--xcodebuild'],
            ['Viewer', 'install--xcodebuild'],
            ['Fixture-Package', 'build--xcodebuild'],
            ['Fixture-Package', 'test--xcodebuild'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.inputs?.includes(`{workspaceRoot}/${SHARED}`))).toStrictEqual([true, true, true, true]);
    });

    it('runs each target that calls xcodebuild into the shared build folder alone, and leaves SwiftPM targets free to run beside others', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build--xcodebuild'],
            ['Viewer', 'install--xcodebuild'],
            ['Viewer', 'pack--ditto'],
            ['Viewer', 'clean--xcodebuild'],
            ['Fixture-Package', 'build--xcodebuild'],
            ['Fixture-Package', 'test--xcodebuild'],
            ['Fixture-Package', 'clean--xcodebuild'],
            ['Signer', 'build--swift-build'],
            ['Signer', 'pack--ditto'],
            ['Viewer', 'build--swift-build'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.parallelism)).toStrictEqual([false, false, false, false, false, false, false, true, true, true]);
    });

    it('hashes the folder of each package target the products it links reach, and no other target or test target of that package', ({ fixture: { graph } }) => {
        const hashed = graph.nodes['Viewer']?.data.targets?.['build--xcodebuild']?.inputs?.filter(Predicate.isString) ?? [];

        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashed.includes(join('{workspaceRoot}', folder, '**/*')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    it.for([
        { case: 'inside the folder of a project another plugin infers nested in its own', nested: { 'apps/Viewer/Sources/project.json': '{"name":"ViewerSources"}' } },
        { case: 'in a folder of its own', nested: {} },
    ])('hashes build--xcodebuild again after an edit to a source of a build file folder $case', async ({ nested }, { workspace }) => {
        modular(workspace, nested);
        const before = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Viewer', 'build--xcodebuild', 'debug');

        workspace.write({ 'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n\n@main\nstruct ViewerApp: App {\n    var body: some Scene {\n        WindowGroup { Text("edited") }\n    }\n}\n' });
        const after = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Viewer', 'build--xcodebuild', 'debug');

        expect(after).not.toBe(before);
    });

    it('archives the application its install command installs at /Applications/Viewer.app below its DSTROOT, as xcodebuild resolves that command', async ({ fixture: { graph, workspace } }) => {
        const { runs } = await targetOptions(install.options, graph, 'Viewer', 'install--xcodebuild');
        const [tool, ...archive] = runs[0] ?? [];

        expect({ invocations: runs.length, tool, landed: settings(workspace, archive).map(({ buildSettings }) => join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME)) }).toStrictEqual({ invocations: 1, tool: 'xcodebuild', landed: ['/Applications/Viewer.app'] });
    });

    it('installs the application into the applications folder xcodebuild names, its bundle identifier approved for screen capture in the replayd ledger under the home xcodebuild states', async ({ fixture: { root, graph, workspace }, onTestFinished }) => {
        const applications = join(root, 'installed');
        vi.stubEnv('CFFIXED_USER_HOME', root);
        vi.stubEnv('XDG_CONFIG_HOME', join(root, '.config'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const { success } = await workspace.execute(install, graph, 'Viewer', 'install--xcodebuild', undefined, { __unparsed__: [`LOCAL_APPS_DIR=${applications}`] });

        const ledger = join(root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist');
        const approved = ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'].map((field) => execFileSync(...workspace.spawned('plutil', ['-extract', `example\\.fixture\\.viewer.${field}`, 'raw', '-o', '-', ledger], { encoding: 'utf-8' })).trim());

        expect({ success, installed: readdirSync(applications), approved }).toStrictEqual({ success: true, installed: ['Viewer.app'], approved: ['4000-01-01T00:00:00Z', '4000-01-01T00:00:00Z'] });
    });

    it('releases an application whose Info.plist states no SUFeedURL through attach alone, with no Sparkle feed to publish', ({ fixture: { graph } }) => {
        expect(Array.intersection(['attach--gh', 'nx-release-publish'], Record.keys(graph.nodes['Viewer']?.data.targets ?? {}))).toStrictEqual(['attach--gh']);
    });

    it('attaches the disk image and the zip a pack writes, and no file of the archive the pack keeps beside them', ({ fixture: { graph } }) => {
        const [glob = ''] = (graph.nodes['Viewer']?.data.targets?.['attach--gh']?.inputs ?? []).flatMap((input) => (Predicate.hasProperty(input, 'dependentTasksOutputFiles') && Predicate.isString(input.dependentTasksOutputFiles) ? [input.dependentTasksOutputFiles] : []));
        const written = ['Viewer.dmg', 'Viewer.zip', 'Viewer.xcarchive/Info.plist', 'Viewer.xcarchive/Products/Applications/Viewer.app/Contents/MacOS/Viewer'].map((file) => join('apple/Viewer', file));

        expect(written.filter((file) => matchesGlob(file, glob))).toStrictEqual(written.slice(0, 2));
    });
});

describe('a package a workspace scheme lists', () => {
    it('builds and tests the package through its workspace scheme in place of swift build and swift test, hashing the Package.resolved the workspace one links to', async ({ fixture: { graph } }) => {
        const targets = ['build--xcodebuild', 'check--xcodebuild', 'test--xcodebuild'] as const;
        const [build, test] = await Promise.all([targetOptions(execute.options, graph, 'Fixture-Package', 'build--xcodebuild'), targetOptions(execute.options, graph, 'Fixture-Package', 'test--xcodebuild')]);

        expect({
            compiled: Array.intersection(['build--swift-build', 'check--swift-build', 'test--swift', ...targets], Record.keys(graph.nodes['Fixture-Package']?.data.targets ?? {})),
            runs: [build.runs, test.runs],
            locked: targets.map((target) => graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs?.includes('{workspaceRoot}/Package.resolved')),
        }).toStrictEqual({ compiled: targets, runs: [invoked('build'), invoked('test')], locked: [true, true, true] });
    });

    it('runs the default plan under xcodebuild sanitizer switches as cached configurations asan and tsan of test--xcodebuild, leaving test--xcodebuild-plans the other plans', async ({ workspace }) => {
        const scheme = 'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme';
        const planned = XCODE[scheme].replace(/<Testables>[\s\S]*<\/Testables>/u, '<TestPlans>\n            <TestPlanReference reference="container:Fixture.xctestplan" default="YES"/>\n            <TestPlanReference reference="container:Performance.xctestplan"/>\n        </TestPlans>');
        const graph = await modular(workspace, { [scheme]: planned, 'Fixture.xctestplan': PLAN, 'Performance.xctestplan': PLAN }).graph({ createNodes, createDependencies }, { outputPath: 'dist' });
        const sanitized = (configuration: string) => targetOptions(execute.options, graph, 'Fixture-Package', 'test--xcodebuild', configuration);
        const [asan, tsan] = await Promise.all([sanitized('asan'), sanitized('tsan')]);
        const targets = graph.nodes['Fixture-Package']?.data.targets;
        const [run = []] = invoked('test');

        expect({ cached: targets?.['test--xcodebuild']?.cache, asan: { runs: asan.runs, results: asan.results }, tsan: { runs: tsan.runs, results: tsan.results }, plans: Record.keys(targets?.['test--xcodebuild-plans']?.configurations ?? {}) }).toStrictEqual({
            cached: true,
            asan: { runs: [[...run, '-testPlan', 'Fixture', '-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES']], results: ['dist/Fixture-Package-Fixture-asan.xcresult'] },
            tsan: { runs: [[...run, '-testPlan', 'Fixture', '-enableThreadSanitizer', 'YES']], results: ['dist/Fixture-Package-Fixture-tsan.xcresult'] },
            plans: ['performance'],
        });
    });

    it('runs the sync generator writing the scheme from SwiftPM before the build and test of the scheme, and before no task of an application scheme', ({ fixture: { root, graph } }) => {
        const synced = (project: string, target: string) => [...collectEnabledTaskSyncGeneratorsFromTaskGraph(taskGraph(graph, [project], [target]), graph, readNxJson(root))];

        expect({ build: synced('Fixture-Package', 'build'), test: synced('Fixture-Package', 'test'), application: synced('Viewer', 'build') }).toStrictEqual({
            build: ['@rasm/nx-apple:package-schemes'],
            test: ['@rasm/nx-apple:package-schemes'],
            application: [],
        });
    });

    it('selects the build, check, and test of the scheme by the folder of every module an edit touches, a module no test target reaches included', ({ fixture: { graph } }) => {
        const folders = MODULES.map((module) => `{workspaceRoot}/${graph.nodes[module]?.data.root}/**/*`);

        expect(Record.fromIterableWith(['build--xcodebuild', 'check--xcodebuild', 'test--xcodebuild'], (target) => [target, Array.intersection(folders, (graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs ?? []).filter(Predicate.isString))])).toStrictEqual({
            'build--xcodebuild': ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            'check--xcodebuild': ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            'test--xcodebuild': ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
        });
    });

    it('hashes build--xcodebuild of the scheme alike after an edit to a file and a folder a module excludes, which SwiftPM never compiles', async ({ workspace }) => {
        modular(workspace, {});
        const before = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Fixture-Package', 'build--xcodebuild');

        workspace.write({ 'apps/Tool/Info.plist': PLIST, 'apps/Tool/server/main.ts': 'console.log("edited");\n' });
        const after = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Fixture-Package', 'build--xcodebuild');

        expect(after).toBe(before);
    });

    it('hashes pack--ditto of an executable module again after an edit to the Info.plist the module excludes, which versions the pack', async ({ workspace }) => {
        modular(workspace, {});
        const before = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Tool', 'pack--ditto');

        workspace.write({ 'apps/Tool/Info.plist': VERSIONED.replace('1.0.0', '1.0.1') });
        const after = await workspace.hashed(await workspace.graph({ createNodes, createDependencies }), 'Tool', 'pack--ditto');

        expect(after).not.toBe(before);
    });

    it('gives an executable module its install, its pack, the attach of the pack, and a clean of the pack output, and a library module no target', ({ fixture: { graph } }) => {
        expect({ Tool: Record.keys(graph.nodes['Tool']?.data.targets ?? {}).toSorted(), Core: Record.keys(graph.nodes['Core']?.data.targets ?? {}) }).toStrictEqual({
            Tool: ['attach', 'attach--gh', 'clean', 'clean--swift-package', 'install', 'install--swift-package', 'pack', 'pack--ditto'],
            Core: [],
        });
        expect(graph.nodes['Tool']?.data.targets?.['clean--swift-package']).toHaveProperty('options', { targets: ['pack--ditto'] });
    });

    it('places the package in one project named after the scheme building it at the workspace folder, holding its own targets, the edges of its test targets, and its manifest and pins as inputs, so no project sits at the workspace root', ({ fixture: { graph } }) => {
        const scheme = graph.nodes['Fixture-Package']?.data;

        expect({
            root: scheme?.root,
            tags: scheme?.tags,
            owned: Array.intersection(['upgrade--swift-package', 'clean--swift-package', 'upgrade--xcodebuild', 'clean--xcodebuild'], Record.keys(scheme?.targets ?? {})),
            edges: graph.dependencies['Fixture-Package'],
            manifest: (['build--xcodebuild', 'check--xcodebuild', 'test--xcodebuild'] as const).map((target) => Array.intersection(['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved'], (scheme?.targets?.[target]?.inputs ?? []).filter(Predicate.isString))),
            rooted: Record.keys(Record.filter(graph.nodes, ({ data: { root } }) => root === '.')),
        }).toStrictEqual({
            root: 'Fixture.xcworkspace',
            tags: ['os:darwin'],
            owned: ['upgrade--swift-package', 'clean--swift-package', 'upgrade--xcodebuild', 'clean--xcodebuild'],
            edges: [{ source: 'Fixture-Package', target: 'Core', type: 'implicit' }],
            manifest: Array.makeBy(3, () => ['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved']),
            rooted: [],
        });
    });

    it('upgrades each local package an Xcode container resolves against through the project the scheme building that package names', ({ fixture: { graph } }) => {
        const upgrades = Record.collect(graph.nodes, (name, { data }) => ({ name, dependsOn: data.targets?.['upgrade--xcodebuild']?.dependsOn ?? [] })).filter(({ dependsOn }) => dependsOn.length > 0);

        expect(Record.fromIterableWith(upgrades, ({ name, dependsOn }) => [name, dependsOn])).toStrictEqual({
            'Fixture-Package': [{ projects: ['Fixture-Package'], target: 'upgrade--swift-package', params: 'forward' }],
            Viewer: [{ projects: ['Fixture-Package'], target: 'upgrade--swift-package', params: 'forward' }],
        });
    });

    it('passes every test the scheme lists through the run executor', async ({ fixture: { root, graph, workspace }, onTestFinished }) => {
        vi.stubEnv('CFFIXED_USER_HOME', root);
        vi.stubEnv('XDG_CONFIG_HOME', join(root, '.config'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const { success } = await workspace.execute(execute, graph, 'Fixture-Package', 'test--xcodebuild');

        expect(success).toBe(true);
    });
});

describe('the graph as a whole', () => {
    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ fixture: { graph, root } }) => {
        expect({ unportable: unportable(graph), machine: JSON.stringify(graph).includes(root) }).toStrictEqual({ unportable: [], machine: false });
    });
});
