import { basename, join } from 'node:path';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Formatter, Match, Predicate, Record, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const plistNode = (value: unknown): Xml.Element =>
    Match.value(value).pipe(
        Match.when(Predicate.isBoolean, (flag) => ({ name: flag ? 'true' : 'false', attributes: {}, children: [] })),
        Match.when(Predicate.isNumber, (num) => ({ name: Number.isInteger(num) ? 'integer' : 'real', attributes: {}, children: [`${num}`] })),
        Match.when(
            (input: unknown): input is readonly unknown[] => Array.isArray(input),
            (items) => ({ name: 'array', attributes: {}, children: items.map(plistNode) }),
        ),
        Match.when(Predicate.isReadonlyObject, (record) => ({ name: 'dict', attributes: {}, children: Record.toEntries(record).flatMap(([key, entry]) => [{ name: 'key', attributes: {}, children: [key] }, plistNode(entry)]) })),
        Match.orElse((text) => ({ name: 'string', attributes: {}, children: [globalThis.String(text)] })),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const PLUGINS = [import.meta.resolve('@rasm/nx-swift/package.json'), import.meta.resolve('@rasm/nx/package.json')] as const;

const packaged = (target: string, folder: string) => `<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="container:${folder}"/>`;

const test = Workspace.it
    .extend('installed', ({ workspace }) => workspace.install(...PLUGINS))
    .extend(
        'plist',
        { scope: 'file' },
        ({}) =>
            (entries: Readonly<Record<string, unknown>>) =>
                `<?xml version="1.0" encoding="UTF-8"?>\n${Effect.runSync(Stream.fromIterable(Xml.toEvents({ name: 'plist', attributes: { version: '1.0' }, children: [plistNode(entries)] })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString))}\n`,
    )
    .extend(
        'swiftpm',
        { scope: 'file' },
        ({}) =>
            (files: Readonly<Record<string, string>>) =>
                Record.map(files, (text, path) => (basename(path) === 'Package.swift' ? `// swift-tools-version: 6.4\nimport PackageDescription\n\n${text}` : text)),
    )
    .extend(
        'application',
        { scope: 'file' },
        ({}) =>
            (
                container: string,
                {
                    project: { files = [], 'build-settings': settings = {}, ...project } = {},
                    target = {},
                    actions = '',
                }: { readonly project?: { readonly files?: readonly unknown[]; readonly 'build-settings'?: Readonly<Record<string, string>>; readonly [key: string]: unknown }; readonly target?: Readonly<Record<string, unknown>>; readonly actions?: string } = {},
            ) => {
                const name = basename(container, '.xcodeproj');
                const app = { name, id: 'A10000000000000000000002', product: `Products/${name}.app`, 'product-type': 'application', 'build-phases': ['compile-sources', 'frameworks', 'resources'], ...target };
                const reference = `<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${app.id}" BuildableName="${basename(app.product)}" BlueprintName="${app.name}" ReferencedContainer="container:${basename(container)}"/>`;
                return {
                    [join(container, 'project.xcproj')]: Formatter.formatJson({
                        'default-configuration': 'Release',
                        configurations: ['Debug', 'Release'],
                        localizations: { development: 'en', supported: ['Base'] },
                        ...project,
                        files: [{ kind: 'folder', path: 'Sources', 'target-membership': [name] }, ...files, { kind: 'group', name: 'Products', children: [{ path: `<PRODUCTS>/${name}.app`, id: 'A10000000000000000000001', type: 'wrapper.application', index: false }] }],
                        targets: [app],
                        'build-settings': { MARKETING_VERSION: '0.1.0', PRODUCT_NAME: '$(TARGET_NAME)', SDKROOT: 'macosx', ...settings },
                    }),
                    [join(container, 'xcshareddata/xcschemes', `${name}.xcscheme`)]:
                        `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="NO" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">${reference}</BuildActionEntry></BuildActionEntries></BuildAction>${actions}<LaunchAction buildConfiguration="Debug"><BuildableProductRunnable runnableDebuggingMode="0">${reference}</BuildableProductRunnable></LaunchAction></Scheme>\n`,
                };
            },
    )
    .extend(
        'scheme',
        { scope: 'file' },
        ({}) =>
            (container: string, name: string, { builds, tests = [], plans = [], folder = '.', projects = [] }: { readonly builds: readonly string[]; readonly tests?: readonly string[]; readonly plans?: readonly string[]; readonly folder?: string; readonly projects?: readonly string[] }) => ({
                [join(container, 'contents.xcworkspacedata')]: `<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0">${[folder, ...projects].map((group) => `<FileRef location="group:${group}"/>`).join('')}</Workspace>\n`,
                [join(container, 'xcshareddata/xcschemes', `${name}-Package.xcscheme`)]: [
                    '<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>',
                    ...builds.map((target) => `<BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">${packaged(target, folder)}</BuildActionEntry>`),
                    '</BuildActionEntries></BuildAction><TestAction buildConfiguration="Debug" shouldUseLaunchSchemeArgsEnv="YES">',
                    ...(plans.length === 0
                        ? ['<Testables>', ...tests.map((target) => `<TestableReference skipped="NO">${packaged(target, folder)}</TestableReference>`), '</Testables>']
                        : ['<TestPlans>', ...plans.map((plan, index) => `<TestPlanReference reference="container:${plan}.xctestplan"${index === 0 ? ' default="YES"' : ''}/>`), '</TestPlans>']),
                    '</TestAction></Scheme>\n',
                ].join(''),
            }),
    )
    .extend('xcode', { scope: 'file' }, ({ plist, swiftpm, application, scheme }) => ({
        '.gitignore': '.build\n',
        ...swiftpm({
            'Package.swift':
                'let package = Package(\n    name: "Fixture",\n    platforms: [.macOS(.v27)],\n    products: [.library(name: "Middle", targets: ["Middle"])],\n    targets: [\n        .target(name: "Core", path: "libs/Core"),\n        .target(name: "Middle", dependencies: ["Core"], path: "libs/Middle"),\n        .target(name: "Loose", path: "libs/Loose"),\n        .executableTarget(name: "Tool", dependencies: ["Middle"], path: "apps/Tool", exclude: ["Info.plist", "server"]),\n        .testTarget(name: "CoreTests", dependencies: ["Core"], path: "libs/tests/CoreTests"),\n    ]\n)\n',
            'apps/Viewer/Package.swift': 'let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Probe", path: "Probe")])\n',
        }),
        'libs/Core/Core.swift': 'public func one() -> Int { 1 }\n',
        'libs/Middle/Middle.swift': 'import Core\n\npublic func two() -> Int { one() + 1 }\n',
        'libs/Loose/Loose.swift': 'public let loose = 0\n',
        'libs/tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n\n@Test func oneIsOne() { #expect(one() == 1) }\n',
        'apps/Tool/main.swift': 'import Middle\n\nprint(two())\n',
        'apps/Tool/Info.plist': plist({ CFBundleShortVersionString: '1.0.0' }),
        'apps/Tool/server/main.ts': 'console.log("server");\n',
        'apps/Viewer/Probe/main.swift': 'print("probe")\n',
        'apps/Viewer/Configs/Base.xcconfig': '#include "Signing.xcconfig"\nCODE_SIGN_ENTITLEMENTS[config=Release] = Support/$(TARGET_NAME)-$(CONFIGURATION).entitlements\n',
        'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements // development\n',
        'apps/Viewer/Support/Info.plist': plist({}),
        'apps/Viewer/Support/Viewer.entitlements': plist({}),
        'apps/Viewer/Support/Viewer-Release.entitlements': plist({}),
        'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n\n@main\nstruct ViewerApp: App {\n    var body: some Scene {\n        WindowGroup { Text("viewer") }\n    }\n}\n',
        ...application('apps/Viewer/Viewer.xcodeproj', {
            project: {
                configurations: ['Debug', 'Release'].map((configuration) => ({ name: configuration, file: 'Configs/Base.xcconfig' })),
                packages: [{ kind: 'local', path: '../..' }],
                files: [{ kind: 'group', name: 'Configs', path: 'Configs', children: [{ path: 'Base.xcconfig' }] }],
                'build-settings': { CODE_SIGN_IDENTITY: '-', CODE_SIGN_STYLE: 'Manual', GENERATE_INFOPLIST_FILE: 'YES', MACOSX_DEPLOYMENT_TARGET: '27.0', SWIFT_VERSION: '6.0' },
            },
            target: { 'build-settings': { PRODUCT_BUNDLE_IDENTIFIER: 'example.viewer', INFOPLIST_FILE: '$(SRCROOT)/Support/Info.plist' }, 'package-product-members': [{ package: '..', 'product-name': 'Middle', 'build-phase': { 'build-phase': 'frameworks' } }] },
        }),
        ...scheme('Fixture.xcworkspace', 'Fixture', { builds: ['Core', 'Middle', 'Loose', 'Tool'], tests: ['CoreTests'], projects: ['apps/Viewer/Viewer.xcodeproj'] }),
    }))
    .extend('benchmarks', { scope: 'file' }, ({ swiftpm }) => ({
        '.gitignore': '.cache/\n.nx/\nnode_modules/\nswift-args.log\n',
        ...swiftpm({
            'packages/core/Package.swift': 'let package = Package(name: "CorePkg", platforms: [.macOS(.v27)], products: [.library(name: "Core", targets: ["Core"])], targets: [.target(name: "Core")])\n',
            'packages/bench-plugin/Package.swift': 'let package = Package(name: "BenchmarkSupport", platforms: [.macOS(.v27)], products: [.plugin(name: "BenchmarkPlugin", targets: ["BenchmarkPlugin"])], targets: [.plugin(name: "BenchmarkPlugin", capability: .buildTool(), path: "Plugins/BenchmarkPlugin")])\n',
            'tests/benchmarks/swift/Package.swift':
                'let package = Package(\n    name: "swift-benchmarks",\n    platforms: [.macOS(.v27)],\n    products: [.executable(name: "SmoothnessHost", targets: ["SmoothnessHost"])],\n    dependencies: [.package(path: "../../../packages/core"), .package(path: "../../../packages/bench-plugin")],\n    targets: [\n        .executableTarget(name: "CoreBenchmarks", dependencies: [.product(name: "Core", package: "core")], path: "Benchmarks/CoreBenchmarks", plugins: [.plugin(name: "BenchmarkPlugin", package: "bench-plugin")]),\n        .executableTarget(name: "SmoothnessHost", dependencies: [.product(name: "Core", package: "core")], path: "Sources/SmoothnessHost"),\n    ]\n)\n',
        }),
        'packages/core/Sources/Core/Core.swift': 'public let coreValue = 42\n',
        'packages/bench-plugin/Plugins/BenchmarkPlugin/Plugin.swift': 'import PackagePlugin\n@main struct BenchmarkPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
        'tests/benchmarks/swift/Benchmarks/CoreBenchmarks/main.swift': 'import Core\nprint(coreValue)\n',
        'tests/benchmarks/swift/Sources/SmoothnessHost/main.swift': 'import Core\nprint(coreValue)\n',
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
