import { appendFileSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import process from 'node:process';
import { Effect, Formatter, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { Workspace } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLaunches = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Array(Schema.Struct({ action: Schema.String, args: Schema.Array(Schema.String), origin: Schema.optionalKey(Schema.String), env: Schema.Record(Schema.String, Schema.String) }))));

const packaged = (target: string, folder: string) => `<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="container:${folder}"/>`;

const plistNode = (value: unknown): Xml.Element =>
    Predicate.isReadonlyObject(value) ? { name: 'dict', attributes: {}, children: Record.toEntries(value).flatMap(([key, entry]) => [{ name: 'key', attributes: {}, children: [key] }, plistNode(entry)]) } : { name: 'string', attributes: {}, children: [Predicate.isString(value) ? value : Formatter.formatJson(value)] };

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('swift', ({ workspace, scratch }) => {
        const folder = scratch('swift-');
        workspace.commands({ swift: `printf '%s\\n' "$*" >> '${folder}/calls.log'\nPATH="\${PATH#*:}" exec swift "$@"` }, { folder });
        return { upgrade: () => appendFileSync(join(folder, 'swift'), '\n'), calls: () => readFileSync(join(folder, 'calls.log'), 'utf-8').trimEnd().split('\n') };
    })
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
    .extend(
        'recordXcode',
        ({ workspace }) =>
            (
                attempts: readonly { readonly failures?: readonly object[]; readonly details?: object; readonly totalTestCount?: number; readonly skippedTests?: number; readonly restart?: boolean; readonly missing?: boolean; readonly status?: number; readonly attachments?: Readonly<Record<string, string>> }[],
                { identifiers = [], errors = [], variables = [] }: { readonly identifiers?: readonly string[]; readonly errors?: readonly string[]; readonly variables?: readonly string[] } = {},
            ) => {
                const path = (name: string) => join(workspace.root, name);
                workspace
                    .write({
                        'script.json': Formatter.formatJson({ attempts, variables, enumeration: { errors, values: [{ enabledTests: identifiers.map((identifier) => ({ identifier })) }] } }),
                        'launches.json': '[]',
                        'runner.mjs': `
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';

const args = process.argv.slice(2);
const option = (flag) => args.find((_, index) => args[index - 1] === flag);
const { attempts, variables, enumeration } = JSON.parse(readFileSync('script.json', 'utf-8'));
const launches = JSON.parse(readFileSync('launches.json', 'utf-8'));
const action = args[0] === 'xcresulttool' ? args[3] : args.includes('-enumerate-tests') ? 'enumerate' : args[0];
const products = option('-testProductsPath');
const origin = products === undefined || action === 'build-for-testing' ? undefined : readFileSync(join(products, 'origin'), 'utf-8');
const env = Object.fromEntries(variables.map((name) => [name, process.env[name]]));
writeFileSync('launches.json', JSON.stringify([...launches, { action, args, origin, env }]));
const execute = () => {
    const index = launches.filter((launch) => launch.action === 'test-without-building').length;
    const { failures = [], details, totalTestCount = 1, skippedTests = 0, restart, missing, status = 0, attachments } = attempts[index] ?? { missing: true, status: 91 };
    const bundle = option('-resultBundlePath');
    restart && console.log('Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.');
    const files = { 'summary.json': JSON.stringify({ testFailures: failures, totalTestCount, skippedTests }), ...(details && { 'test-details.json': JSON.stringify(details) }), ...attachments };
    missing || mkdirSync(bundle, { recursive: true });
    missing || Object.entries(files).forEach(([file, contents]) => writeFileSync(join(bundle, file), contents));
    process.exitCode = status;
};
const actions = {
    'build-for-testing': () => {
        mkdirSync(products, { recursive: true });
        writeFileSync(join(products, 'origin'), products);
    },
    'test-without-building': execute,
    enumerate: () => writeFileSync(option('-test-enumeration-output-path'), JSON.stringify(enumeration)),
    summary: () => process.stdout.write(readFileSync(join(option('--path'), 'summary.json'))),
    'test-details': () => process.stdout.write(readFileSync(join(option('--path'), 'test-details.json'))),
};
actions[action]();
`,
                    })
                    .commands(Struct.Record(['xcodebuild', 'xcrun'], `exec '${process.execPath}' '${path('runner.mjs')}' "$@"`));
                const launches = () => decodeLaunches(readFileSync(path('launches.json'), 'utf-8'));
                const runs = () =>
                    launches()
                        .filter(({ action }) => action === 'test-without-building')
                        .map(({ args }) => args.slice(1, args.indexOf('-resultBundlePath')));
                return { launches, runs, path };
            },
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
    .extend('signed', { scope: 'file' }, ({ xcode, swiftpm, plist }) => ({
        ...xcode,
        ...swiftpm({
            'packages/signer/Package.swift': `let package = Package(
    name: "Signer",
    products: [.executable(name: "signer-cli", targets: ["Signer"])],
    targets: [
        .target(name: "SignerSupport", path: "Sources", exclude: ["Signer"]),
        .executableTarget(name: "Signer", dependencies: ["SignerSupport"], exclude: ["Info.plist", "Signer.entitlements"])
    ])
`,
        }),
        'packages/signer/Sources/Support.swift': 'public let executable = "signer"\n',
        'packages/signer/Sources/Signer/main.swift': 'import SignerSupport\nprint(executable)\n',
        'packages/signer/Sources/Signer/Info.plist': plist({ CFBundleShortVersionString: '1.0.0' }),
        'packages/signer/Sources/Signer/Signer.entitlements': plist({}),
    }))
    .extend('layouts', { scope: 'file' }, ({ swiftpm }) =>
        swiftpm({
            'Package.swift': `let layouts: [Target.Dependency] = ["InkABI", "ShapeABI"]
let package = Package(name: "Studio", targets: [
    .systemLibrary(name: "InkABI", path: "libs/cpp/ink"),
    .systemLibrary(name: "ShapeABI", path: "libs/cpp/shape"),
    .systemLibrary(name: "ParametersLayout", path: "libs/cpp/parameters"),
    .plugin(name: "PresetsPlugin", capability: .buildTool()),
    .plugin(name: "InterfaceDigestPlugin", capability: .buildTool()),
    .executableTarget(name: "Colors", dependencies: layouts, swiftSettings: [.define("PRESETS_Ink")], plugins: ["PresetsPlugin"]),
    .executableTarget(name: "Shapes", dependencies: layouts, swiftSettings: [.define("INTERFACE_DIGEST_ShapeABI")], plugins: ["InterfaceDigestPlugin"]),
    .executableTarget(name: "Manual", dependencies: layouts, cSettings: [.define("PRESETS_Ink")],
        swiftSettings: [.define("PRESETS_ShapeABI"), .define("INTERFACE_DIGEST_Ink"), .define("PRESETS_ink"), .define("INTERFACE_DIGEST_shapeABI"), .define("INTERFACE_DIGEST_ShapeABI", .when(configuration: .debug))],
        plugins: ["PresetsPlugin", "InterfaceDigestPlugin"])
])
`,
            ...Struct.Record(['Sources/Colors/main.swift', 'Sources/Shapes/main.swift', 'Sources/Manual/main.swift'], 'import Ink\nimport Shape\n'),
            ...Struct.Record(['Plugins/PresetsPlugin/Plugin.swift', 'Plugins/InterfaceDigestPlugin/Plugin.swift'], 'import PackagePlugin\n'),
            '.config/cmake/digest.cmake': 'set(algorithm SHA256)\n',
            '.config/cmake/package.cmake': 'include(digest.cmake)\n',
            'libs/cpp/ink/module.modulemap': 'module Ink { header "ink.h" use Palette use ParametersLayout export * }\n',
            'libs/cpp/shape/module.modulemap': 'module Shape { header "shape.h" use Geometry export * }\n',
            'libs/cpp/palette/module.modulemap': 'module Palette { header "palette.h" export * }\n',
            'libs/cpp/palette/palette.h': 'struct color { float r; };\n',
            'libs/cpp/palette/colors.json': '{}\n',
            'libs/cpp/geometry/module.modulemap': 'module Geometry { header "geometry.h" export * }\n',
            'libs/cpp/geometry/geometry.h': 'struct point { float x; };\n',
            'libs/cpp/parameters/module.modulemap': 'module ParametersLayout { header "parameters.h" export * }\n',
            'libs/cpp/parameters/parameters.h': 'struct parameter { int count; };\n',
            'libs/cpp/parameters/listing/outputs.jq': '.records\n',
            ...Record.fromEntries(
                ['ink', 'shape'].flatMap((name) => [
                    [`libs/cpp/${name}/project.json`, Formatter.formatJson({ name })],
                    [`libs/cpp/${name}/CMakeLists.txt`, `add_library(${name} SHARED ${name}.c)\ntarget_sources(${name} PUBLIC FILE_SET HEADERS FILES ${name}.h)\n`],
                    [`libs/cpp/${name}/${name}.h`, `int ${name}(void);\n`],
                    [`libs/cpp/${name}/${name}.c`, `int ${name}(void) { return 1; }\n`],
                ]),
            ),
        }),
    )
    .extend('benchmarks', { scope: 'file' }, ({ swiftpm }) => ({
        '.gitignore': '.cache/\n.nx/\nnode_modules/\nswift-args.log\n',
        ...swiftpm({
            'packages/core/Package.swift': 'let package = Package(name: "CorePkg", platforms: [.macOS(.v27)], products: [.library(name: "Core", targets: ["Core"])], targets: [.target(name: "Core")])\n',
            'packages/bench-plugin/Package.swift': 'let package = Package(name: "BenchmarkTools", platforms: [.macOS(.v27)], products: [.plugin(name: "BenchmarkPlugin", targets: ["BenchmarkPlugin"])], targets: [.plugin(name: "BenchmarkPlugin", capability: .buildTool(), path: "Plugins/BenchmarkPlugin")])\n',
            'tests/benchmarks/swift/Package.swift': `let package = Package(
    name: "swift-benchmarks",
    platforms: [.macOS(.v27)],
    products: [.executable(name: "SmoothnessHost", targets: ["SmoothnessHost"])],
    traits: [.trait(name: "AllocationCounting")],
    dependencies: [.package(path: "../../../packages/core"), .package(path: "../../../packages/bench-plugin")],
    targets: [
        .target(name: "BenchmarkSupport", path: "Support"),
        .executableTarget(name: "CoreBenchmarks", dependencies: ["BenchmarkSupport", .product(name: "Core", package: "core")], path: "Benchmarks/CoreBenchmarks", plugins: [.plugin(name: "BenchmarkPlugin", package: "bench-plugin")]),
        .executableTarget(name: "DataBenchmarks", dependencies: ["BenchmarkSupport"], path: "Benchmarks/DataBenchmarks",
                          exclude: ["Fixtures/record-session.sh"], resources: [.copy("Fixtures/session.jsonl")],
                          plugins: [.plugin(name: "BenchmarkPlugin", package: "bench-plugin")]),
        .executableTarget(name: "MetalBenchmarks", dependencies: ["BenchmarkSupport"], path: "Benchmarks/MetalBenchmarks", linkerSettings: [.linkedFramework("Metal")], plugins: [.plugin(name: "BenchmarkPlugin", package: "bench-plugin")]),
        .executableTarget(name: "SmoothnessHost", dependencies: [.product(name: "Core", package: "core")], path: "Sources/SmoothnessHost"),
        .testTarget(name: "BenchmarkSupportTests", dependencies: ["BenchmarkSupport"]),
    ]
)
`,
        }),
        'packages/core/Sources/Core/Core.swift': 'public let coreValue = 42\n',
        'packages/bench-plugin/Plugins/BenchmarkPlugin/Plugin.swift': 'import PackagePlugin\n@main struct BenchmarkPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
        'tests/benchmarks/swift/Support/Measurement.swift': 'public let sampleCount = 20\n',
        'tests/benchmarks/swift/Benchmarks/CoreBenchmarks/main.swift': 'import BenchmarkSupport\nimport Core\nprint(coreValue, sampleCount)\n',
        'tests/benchmarks/swift/Benchmarks/DataBenchmarks/DataBenchmarks.swift': 'import BenchmarkSupport\nimport Foundation\n@main struct Cases { static func main() { print(sampleCount, Bundle.module.url(forResource: "session", withExtension: "jsonl") != nil) } }\n',
        'tests/benchmarks/swift/Benchmarks/DataBenchmarks/Fixtures/session.jsonl': '{"frame":1}\n',
        'tests/benchmarks/swift/Benchmarks/DataBenchmarks/Fixtures/record-session.sh': 'exit 1\n',
        'tests/benchmarks/swift/Benchmarks/MetalBenchmarks/MetalBenchmarks.swift': 'import BenchmarkSupport\n@main struct Cases { static func main() { print(sampleCount) } }\n',
        'tests/benchmarks/swift/Sources/SmoothnessHost/main.swift': 'import Core\nprint(coreValue)\n',
        'tests/benchmarks/swift/Tests/BenchmarkSupportTests/MeasurementTests.swift': 'import BenchmarkSupport\nimport Testing\n\n@Test func value() { #expect(sampleCount == 20) }\n',
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
