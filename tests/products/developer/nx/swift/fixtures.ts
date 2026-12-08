import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync } from 'node:fs';
import { machine } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { env } from 'node:process';
import swiftPlugin from '@rasm/nx-swift';
import * as Testing from '@rasm/testing/nx';
import type { Workspace } from '@rasm/testing/workspace';
import { Array, Effect, Function, Option, Record, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOOLS = '// swift-tools-version: 6.4\nimport PackageDescription\n\n';
const SHELL = 'x; touch pwned';
const PLIST = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n';
const VERSIONED = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.0.0</string></dict></plist>\n';
const FEED_PLIST = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>SUFeedURL</key><string>$(SPARKLE_FEED_URL)</string></dict></plist>\n';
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
const INSTALLED = [import.meta.resolve('@rasm/nx-swift/package.json'), import.meta.resolve('@rasm/nx/package.json')] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String, DSTROOT: Schema.String, TARGET_BUILD_DIR: Schema.String, WRAPPER_NAME: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);
const PlatformsMetadata = Schema.Struct({ platforms: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlatforms = (metadata: unknown) => Option.getOrThrow(Schema.decodeUnknownOption(PlatformsMetadata)(metadata)).platforms;

const settings = (workspace: Workspace, argv: readonly string[]) => Effect.runSync(Schema.decodeEffect(Settings)(execFileSync(...workspace.spawned('xcodebuild', ['-showBuildSettings', '-json', ...argv], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: workspace.root } }))));

const invoked = (action: string) => [['xcodebuild', action, '-workspace', 'Fixture.xcworkspace', '-skipMacroValidation', '-skipPackagePluginValidation', '-onlyUsePackageVersionsFromResolvedFile', '-scheme', 'Fixture-Package', '-destination', `platform=macOS,arch=${machine()},variant=macos`]];

const compiledBy = (workspace: Workspace, folder: string) =>
    Effect.runSync(Schema.decodeEffect(Described)(execFileSync(...workspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' })))).targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source)));

const resolved = (path: string): string => (existsSync(path) ? realpathSync(path) : join(resolved(dirname(path)), basename(path)));

const modular = (workspace: Workspace, nested: Record.ReadonlyRecord<string, string>) => workspace.install(...INSTALLED).write({ '.gitignore': '.build\n', ...Record.filter(PACKAGES, (_, at) => !at.startsWith('packages/') && !at.startsWith(SHELL)), ...XCODE, ...nested });

const unregisterLaunchServices = (root: string) => {
    const registered = readdirSync(root, { recursive: true, withFileTypes: true })
        .filter((entry) => entry.isFile() && entry.name === 'registered-launchservices.txt')
        .flatMap((entry) => readFileSync(join(entry.parentPath, entry.name), 'utf-8').split('\n').filter(Boolean).map(resolved));
    Array.match(Array.dedupe(registered), {
        onEmpty: Function.constVoid,
        onNonEmpty: (bundles) => execFileSync('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', ['-u', ...bundles]),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Testing.it.extend('fixture', { scope: 'file' }, ({ fileWorkspace }, { onCleanup }) =>
    Effect.runPromise(
        Effect.gen(function* () {
            const [temporary, scratch] = [Option.fromUndefinedOr(env['TMPDIR']), join(fileWorkspace.root, 'tmp')];
            mkdirSync(scratch, { recursive: true });
            Object.assign(env, { TMPDIR: scratch });
            onCleanup(() => {
                Option.match(temporary, { onNone: () => delete env['TMPDIR'], onSome: (at) => Object.assign(env, { TMPDIR: at }) });
                unregisterLaunchServices(fileWorkspace.root);
            });
            vi.stubEnv('XCODE_XCCONFIG_FILE', join(fileWorkspace.root, SHARED));
            const graph = yield* Effect.promise(() =>
                fileWorkspace
                    .install(...INSTALLED)
                    .write({ ...PACKAGES, ...XCODE, '.config/hk.pkl': '// fixture\n', [SHARED]: 'SWIFT_TREAT_WARNINGS_AS_ERRORS = NO\n' })
                    .graph(swiftPlugin, { outputPath: 'dist' }),
            );
            vi.unstubAllEnvs();
            const fetched = ['packages/remote/Package.resolved', 'packages/remote/.build/workspace-state.json', 'packages/remote/.build/checkouts'].filter((at) => existsSync(join(fileWorkspace.root, at)));
            return { root: fileWorkspace.root, graph, workspace: fileWorkspace, fetched };
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { compiledBy, FEED_PLIST, INSTALLED, invoked, it, MODULES, modular, PACKAGED, PACKAGES, PLAN, PLIST, readPlatforms, settings, SHARED, TOOLS, unregisterLaunchServices, VERSIONED, XCODE };
