import { basename } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { pack } from '@rasm/nx-swift/executors/pack/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetNames = (edges: readonly { readonly target: string }[] | undefined) => (edges ?? []).map(({ target }) => target).toSorted();

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('custom SwiftPM and Xcode graph topologies', () => {
    it('links an executable module to the package node that owns a local product target with the package name', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'packages/provider/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Provider", products: [.library(name: "Shared", targets: ["Provider"])], targets: [.target(name: "Provider")])\n`,
                'packages/provider/Sources/Provider/Provider.swift': 'public let shared = 1\n',
                'packages/consumer/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Consumer", dependencies: [.package(path: "../provider")], targets: [.executableTarget(name: "Tool", dependencies: [.product(name: "Shared", package: "provider")])])\n`,
                'packages/consumer/Sources/Tool/main.swift': 'import Provider\nprint(shared)\n',
                'PackageOwner.xcworkspace/contents.xcworkspacedata': '<Workspace version="1.0"><FileRef location="group:packages/provider"/></Workspace>\n',
                'PackageOwner.xcworkspace/xcshareddata/xcschemes/Provider-Package.xcscheme': `<Scheme version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry>${Fixture.PACKAGED('Provider').replace('container:', 'container:packages/provider')}</BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
            })
            .graph(swiftPlugin);

        expect(graph.dependencies['Tool']).toStrictEqual([{ source: 'Tool', target: 'Provider-Package', type: 'implicit' }]);
    });

    it('links each product to package its reference names and hashes sources of local products it uses only', async ({ workspace }) => {
        const product = 'Shared';
        const graph = await workspace
            .write({
                'packages/consumer/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Consumer", dependencies: [.package(name: "MyProvider", path: "../provider-one"), .package(path: "../provider-two"), .package(url: "https://example.org/remote", from: "1.0.0")], targets: [.target(name: "Tool", dependencies: [.product(name: "${product}", package: "MyProvider")]), .target(name: "RemoteTool", dependencies: [.product(name: "${product}", package: "remote")])])\n`,
                'packages/consumer/Sources/Tool/Tool.swift': 'import One\npublic let tool = 1\n',
                'packages/consumer/Sources/RemoteTool/RemoteTool.swift': 'public let tool = 2\n',
                'packages/provider-one/Package.swift': `${Fixture.TOOLS}let package = Package(name: "ProviderOne", products: [.library(name: "${product}", targets: ["One"])], targets: [.target(name: "One")])\n`,
                'packages/provider-one/Sources/One/One.swift': 'public let one = 1\n',
                'packages/provider-two/Package.swift': `${Fixture.TOOLS}let package = Package(name: "ProviderTwo", products: [.library(name: "${product}", targets: ["Two"])], targets: [.target(name: "Two")])\n`,
                'packages/provider-two/Sources/Two/Two.swift': 'public let two = 2\n',
            })
            .graph(swiftPlugin);
        const inputs = graph.nodes['Consumer']?.data.targets?.['build']?.inputs ?? [];

        expect({ edges: [graph.dependencies['Tool'], graph.dependencies['RemoteTool']], sources: ['provider-one/Sources/One', 'provider-two/Sources/Two'].map((path) => inputs.includes(`{workspaceRoot}/packages/${path}/**/*`)) }).toStrictEqual({
            edges: [[{ source: 'Tool', target: 'One', type: 'implicit' }], []],
            sources: [true, false],
        });
    });

    it('packs the executable of a Swift package and the application of an Xcode project in one folder through one target with disjoint outputs', async ({ workspace }) => {
        const graph = await Fixture.modular(workspace, {
            'apps/Viewer/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Viewer", path: "Probe")])\n`,
            'apps/Viewer/Probe/Info.plist': Fixture.VERSIONED,
        }).graph(swiftPlugin, { outputPath: 'dist' });
        const dev = await Workspace.targetOptions(pack.options, { graph, project: 'Viewer', target: 'pack' });
        const release = await Workspace.targetOptions(pack.options, { graph, project: 'Viewer', target: 'pack', configuration: 'release' });

        expect({
            executables: (dev.products ?? []).map(({ executable }) => basename(executable)),
            releaseArchives: (release.exports ?? []).map(({ archive }) => basename(archive ?? '')),
            devWritten: Workspace.outputs({ graph, project: 'Viewer', target: 'pack' }).toSorted(),
            releaseWritten: Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' }).toSorted(),
            archiveWritten: Workspace.outputs({ graph, project: 'Viewer', target: 'build', configuration: 'release' }).toSorted(),
        }).toStrictEqual({
            executables: ['Viewer'],
            releaseArchives: ['Viewer.xcarchive'],
            devWritten: ['dist/packages/Viewer/*.zip', 'dist/products/Viewer/Viewer.zip'],
            releaseWritten: ['dist/packages/Viewer/*.dmg', 'dist/products/Viewer/Viewer.zip'],
            archiveWritten: ['.cache/swiftpm/apps/Viewer/.build/out/Products/Release/Viewer', 'dist/archives/Viewer/Viewer.xcarchive'],
        });
    });

    it('hashes build again after an edit to a source of a build file folder inside the folder of a project another plugin infers nested in its own', async ({ workspace }) => {
        Fixture.modular(workspace, { 'apps/Viewer/Sources/project.json': '{"name":"ViewerSources"}' });
        const before = await workspace.hashed({ graph: await workspace.graph(swiftPlugin), project: 'Viewer', target: 'build', configuration: 'debug' });

        workspace.write({ 'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n\n@main\nstruct ViewerApp: App {\n    var body: some Scene {\n        WindowGroup { Text("edited") }\n    }\n}\n' });
        const after = await workspace.hashed({ graph: await workspace.graph(swiftPlugin), project: 'Viewer', target: 'build', configuration: 'debug' });

        expect(after).not.toBe(before);
    });

    it('resolves SUFeedURL through xcconfig settings and wires nx-release-publish with structured argv commands only when sparkle is configured', async ({ workspace }) => {
        const files = {
            'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements\nSPARKLE_FEED_URL = https:/$()/updates.example.com/$(PRODUCT_NAME)/appcast.xml\n',
            'apps/Viewer/Support/Info.plist': Fixture.FEED_PLIST,
        };
        const unconfigured = await Fixture.modular(workspace, files).graph(swiftPlugin, { outputPath: 'dist' });
        const graph = await workspace.graph(swiftPlugin, {
            outputPath: 'dist',
            exportOptions: 'custom/ExportOptions.plist',
            sparkle: {
                remote: ':s3:feeds',
                env: { RCLONE_S3_PROVIDER: 'Cloudflare' },
                credentials: ['SPARKLE_ED_PRIVATE_KEY', 'RCLONE_S3_ENDPOINT', 'RCLONE_S3_ACCESS_KEY_ID', 'RCLONE_S3_SECRET_ACCESS_KEY'],
            },
        });
        const viewer = graph.nodes['Viewer']?.data;
        const publish = viewer?.targets?.['nx-release-publish'];
        const publishOptions = await Workspace.targetOptions(releasePublish.options, { graph, project: 'Viewer', target: 'nx-release-publish', configuration: 'release' });

        expect({
            unconfiguredHasPublish: 'nx-release-publish' in (unconfigured.nodes['Viewer']?.data.targets ?? {}),
            unconfiguredFeed: unconfigured.nodes['Viewer']?.data.release?.version?.versionActionsOptions,
            versionActionsOptions: viewer?.release?.version?.versionActionsOptions,
            executor: publish?.executor,
            dependsOn: publish?.dependsOn,
            env: publishOptions.env,
            credentials: publishOptions.credentials,
            commands: publishOptions.commands,
            exportInput: viewer?.targets?.['pack']?.inputs?.includes('{workspaceRoot}/custom/ExportOptions.plist'),
        }).toStrictEqual({
            unconfiguredHasPublish: false,
            unconfiguredFeed: { manifest: 'Viewer.xcodeproj/project.xcproj', feed: 'https://updates.example.com/Viewer/appcast.xml' },
            versionActionsOptions: { manifest: 'Viewer.xcodeproj/project.xcproj', feed: 'https://updates.example.com/Viewer/appcast.xml' },
            executor: '@rasm/nx:release-publish',
            dependsOn: ['pack'],
            env: { RCLONE_S3_PROVIDER: 'Cloudflare' },
            credentials: ['SPARKLE_ED_PRIVATE_KEY', 'RCLONE_S3_ENDPOINT', 'RCLONE_S3_ACCESS_KEY_ID', 'RCLONE_S3_SECRET_ACCESS_KEY'],
            commands: [
                ['rclone', 'sync', ':s3:feeds/Viewer', '{args.scratch}'],
                ['sh', '-c', 'dest=$(basename "$1" .dmg) && cp "$1" "$2/${dest}-$3.dmg"', '_', '{args.file}', '{args.scratch}', '{args.version}'],
                ['sh', '-c', 'printenv SPARKLE_ED_PRIVATE_KEY | generate_appcast "$@"', '_', '--ed-key-file', '-', '--download-url-prefix', 'https://updates.example.com/Viewer/', '--auto-prune-update-files', '{args.scratch}'],
                ['rclone', 'sync', '{args.scratch}', ':s3:feeds/Viewer'],
            ],
            exportInput: true,
        });
    });

    it('excludes markdown edits inside Xcode project roots from invalidating build', async ({ workspace }) => {
        Fixture.modular(workspace, { 'apps/Viewer/README.md': '# Viewer\n' });
        const before = await workspace.hashed({ graph: await workspace.graph(swiftPlugin), project: 'Viewer', target: 'build', configuration: 'debug' });

        workspace.write({ 'apps/Viewer/README.md': '# Viewer updated\n' });
        const after = await workspace.hashed({ graph: await workspace.graph(swiftPlugin), project: 'Viewer', target: 'build', configuration: 'debug' });

        expect(after).toBe(before);
    });

    it('links an Xcode project referencing a produced build file to its producer project across both cold and warm graphs', async ({ workspace }) => {
        const producer = {
            'libs/helper/project.json': Formatter.formatJson({
                name: 'helper',
                targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/apps/Viewer/Sources/Generated.swift'] } },
            }),
            'apps/Viewer/Sources/Generated.swift': 'public let generated = 1\n',
        };
        Fixture.modular(workspace, producer);

        const cold = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const warm = await workspace.graph(swiftPlugin, { outputPath: 'dist' });

        expect({
            cold: cold.dependencies['Viewer']?.filter(({ target }) => target === 'helper'),
            warm: warm.dependencies['Viewer']?.filter(({ target }) => target === 'helper'),
        }).toStrictEqual({
            cold: [{ source: 'Viewer', target: 'helper', type: 'implicit' }],
            warm: [{ source: 'Viewer', target: 'helper', type: 'implicit' }],
        });
    });

    it('excludes uncompiled module files from scheme build hashing while still hashing excluded Info.plist into executable pack', async ({ workspace }) => {
        Fixture.modular(workspace, {});
        const beforeGraph = await workspace.graph(swiftPlugin);
        const [buildBefore, packBefore] = await Promise.all([workspace.hashed({ graph: beforeGraph, project: 'Fixture-Package', target: 'build' }), workspace.hashed({ graph: beforeGraph, project: 'Tool', target: 'pack' })]);

        workspace.write({ 'apps/Tool/Info.plist': Fixture.VERSIONED.replace('1.0.0', '1.0.1'), 'apps/Tool/server/main.ts': 'console.log("edited");\n' });
        const afterGraph = await workspace.graph(swiftPlugin);
        const [buildAfter, packAfter] = await Promise.all([workspace.hashed({ graph: afterGraph, project: 'Fixture-Package', target: 'build' }), workspace.hashed({ graph: afterGraph, project: 'Tool', target: 'pack' })]);

        expect({ buildStable: buildAfter === buildBefore, packChanged: packAfter !== packBefore }).toStrictEqual({ buildStable: true, packChanged: true });
    });

    it('runs alternate test plans and sanitizers separately and rebuilds test products on a default plan edit', async ({ workspace }) => {
        vi.stubEnv('XCODE_XCCONFIG_FILE', undefined);
        const scheme = 'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme';
        const planned = Fixture.XCODE[scheme].replace(/<Testables>[\s\S]*<\/Testables>/u, '<TestPlans>\n            <TestPlanReference reference="container:Fixture.xctestplan" default="YES"/>\n            <TestPlanReference reference="container:Performance.xctestplan"/>\n        </TestPlans>');
        Fixture.modular(workspace, { [scheme]: planned, 'Fixture.xctestplan': Fixture.PLAN, 'Performance.xctestplan': Fixture.PLAN });
        const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const configured = (configuration: string) => Workspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'test', configuration });
        const [asan, tsan, performance] = await Promise.all([configured('asan'), configured('tsan'), configured('performance')]);
        const targets = graph.nodes['Fixture-Package']?.data.targets;
        const selection = (runs: readonly (readonly string[])[]) => runs.map((args) => [args[1], ...args.slice(args.indexOf('-testPlan') + 1)]);
        const buildBefore = await workspace.hashed({ graph, project: 'Fixture-Package', target: 'build' });
        const testBefore = await workspace.hashed({ graph, project: 'Fixture-Package', target: 'test' });

        workspace.write({ 'Fixture.xctestplan': Fixture.PLAN.replace('"Test Scheme Action"', '"Perf Updated"') });
        const afterGraph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const buildAfter = await workspace.hashed({ graph: afterGraph, project: 'Fixture-Package', target: 'build' });
        const testAfter = await workspace.hashed({ graph: afterGraph, project: 'Fixture-Package', target: 'test' });

        expect({
            cached: targets?.['test']?.cache,
            asan: { runs: selection(asan.runs), results: asan.results },
            tsan: { runs: selection(tsan.runs), results: tsan.results },
            performance: { runs: selection(performance.runs), results: performance.results },
            hasSeparatePlansTarget: 'test--xcodebuild-plans' in (targets ?? {}),
            buildChanged: buildAfter !== buildBefore,
            testChanged: testAfter !== testBefore,
        }).toStrictEqual({
            cached: true,
            asan: { runs: [['test', 'Fixture', '-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES']], results: ['dist/results/Fixture-Package-Fixture-asan.xcresult'] },
            tsan: { runs: [['test', 'Fixture', '-enableThreadSanitizer', 'YES']], results: ['dist/results/Fixture-Package-Fixture-tsan.xcresult'] },
            performance: { runs: [['test', 'Performance']], results: ['dist/results/Fixture-Package-Performance.xcresult'] },
            hasSeparatePlansTarget: false,
            buildChanged: true,
            testChanged: true,
        });
    });

    it('emits package-to-module and Xcode-to-linked-product edges across cold and warm graphs without cycles or sibling leakage', async ({ workspace }) => {
        Fixture.modular(workspace, {});
        const cold = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const warm = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const [toolPackBefore, viewerBuildBefore, schemeBuildBefore, schemeTestBefore] = await Promise.all([
            workspace.hashed({ graph: warm, project: 'Tool', target: 'pack' }),
            workspace.hashed({ graph: warm, project: 'Viewer', target: 'build', configuration: 'debug' }),
            workspace.hashed({ graph: warm, project: 'Fixture-Package', target: 'build' }),

            workspace.hashed({ graph: warm, project: 'Fixture-Package', target: 'test' }),
        ]);

        workspace.write({ 'libs/tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n\n@Test func oneIsStillOne() { #expect(one() == 1) }\n' });
        const afterTest = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const [schemeBuildAfterTest, schemeTestAfterTest] = await Promise.all([
            workspace.hashed({ graph: afterTest, project: 'Fixture-Package', target: 'build' }),

            workspace.hashed({ graph: afterTest, project: 'Fixture-Package', target: 'test' }),
        ]);

        workspace.write({ 'libs/Loose/Loose.swift': 'public let loose = 1\n' });
        const afterSibling = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const [toolPackAfterSibling, viewerBuildAfterSibling, schemeBuildAfterSibling] = await Promise.all([
            workspace.hashed({ graph: afterSibling, project: 'Tool', target: 'pack' }),
            workspace.hashed({ graph: afterSibling, project: 'Viewer', target: 'build', configuration: 'debug' }),
            workspace.hashed({ graph: afterSibling, project: 'Fixture-Package', target: 'build' }),
        ]);

        workspace.write({ 'libs/Core/Core.swift': 'public func one() -> Int { 2 }\n' });
        const afterCore = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
        const [toolPackAfterCore, viewerBuildAfterCore] = await Promise.all([workspace.hashed({ graph: afterCore, project: 'Tool', target: 'pack' }), workspace.hashed({ graph: afterCore, project: 'Viewer', target: 'build', configuration: 'debug' })]);

        expect({
            coldScheme: targetNames(cold.dependencies['Fixture-Package']),
            warmScheme: targetNames(warm.dependencies['Fixture-Package']),
            coldViewer: targetNames(cold.dependencies['Viewer']),
            warmViewer: targetNames(warm.dependencies['Viewer']),
            toolPackStableOnSibling: toolPackAfterSibling === toolPackBefore,
            viewerBuildStableOnSibling: viewerBuildAfterSibling === viewerBuildBefore,
            schemeBuildChangedOnSibling: schemeBuildAfterSibling !== schemeBuildBefore,
            toolPackChangedOnCore: toolPackAfterCore !== toolPackBefore,
            viewerBuildChangedOnCore: viewerBuildAfterCore !== viewerBuildBefore,
            schemeBuildChangedOnTest: schemeBuildAfterTest !== schemeBuildBefore,
            schemeTestChangedOnTest: schemeTestAfterTest !== schemeTestBefore,
        }).toStrictEqual({
            coldScheme: ['Core', 'Loose', 'Middle', 'Tool'],
            warmScheme: ['Core', 'Loose', 'Middle', 'Tool'],
            coldViewer: ['Middle', 'Probe'],
            warmViewer: ['Middle', 'Probe'],
            toolPackStableOnSibling: true,
            viewerBuildStableOnSibling: true,
            schemeBuildChangedOnSibling: true,
            toolPackChangedOnCore: true,
            viewerBuildChangedOnCore: true,
            schemeBuildChangedOnTest: true,
            schemeTestChangedOnTest: true,
        });
    });

    it('links a workspace scheme package to a co-located app target with no test target without creating a cycle back from the app', async ({ workspace }) => {
        workspace.write({
            'Package.swift': `${Fixture.TOOLS}let package = Package(\n    name: "Suite",\n    platforms: [.macOS(.v27)],\n    products: [.library(name: "Core", targets: ["Core"]), .library(name: "Studio", targets: ["Studio"])],\n    targets: [\n        .target(name: "Core", path: "libs/Core"),\n        .target(name: "Studio", dependencies: ["Core"], path: "apps/Studio", exclude: ["Studio.xcodeproj", "Info.plist"]),\n        .testTarget(name: "CoreTests", dependencies: ["Core"], path: "tests/CoreTests"),\n    ]\n)\n`,
            'libs/Core/Core.swift': 'public let core = 1\n',
            'apps/Studio/Studio.swift': 'import Core\npublic let studio = core\n',
            'apps/Studio/Info.plist': Fixture.PLIST,
            'tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n@Test func checkCore() { #expect(core == 1) }\n',
            'apps/Studio/Studio.xcodeproj/project.xcproj': `{ "default-configuration": "Release", "configurations": [ "Debug", "Release" ], "localizations": { "development": "en", "supported": [ "Base" ] }, "packages": [ { "kind": "local", "path": "../.." } ], "files": [ { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Studio.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] } ], "targets": [ { "name": "Studio", "id": "A10000000000000000000002", "product": "Products/Studio.app", "product-type": "application", "build-phases": [ "compile-sources", "frameworks" ], "build-settings": { "INFOPLIST_FILE": "$(SRCROOT)/Info.plist" }, "package-product-members": [ { "package": "..", "product-name": "Studio", "build-phase": { "build-phase": "frameworks" } } ] } ], "build-settings": { "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx" } }\n`,
            'apps/Studio/Studio.xcodeproj/xcshareddata/xcschemes/Studio.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForArchiving="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="Studio.app" BlueprintName="Studio" ReferencedContainer="container:Studio.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
            'Suite.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/><FileRef location="group:apps/Studio/Studio.xcodeproj"/></Workspace>\n',
            'Suite.xcworkspace/xcshareddata/xcschemes/Suite-Package.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForAnalyzing="YES">${Fixture.PACKAGED('Core')}</BuildActionEntry><BuildActionEntry buildForRunning="YES" buildForAnalyzing="YES">${Fixture.PACKAGED('Studio')}</BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`,
        });

        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);

        expect({
            coldScheme: targetNames(cold.dependencies['Suite-Package']),
            warmScheme: targetNames(warm.dependencies['Suite-Package']),
            coldStudio: targetNames(cold.dependencies['Studio']),
            warmStudio: targetNames(warm.dependencies['Studio']),
        }).toStrictEqual({
            coldScheme: ['Core', 'Studio'],
            warmScheme: ['Core', 'Studio'],
            coldStudio: ['Core'],
            warmStudio: ['Core'],
        });
    });

    it('keeps standalone SwiftPM build stable when only a test target source changes while invalidating test', async ({ workspace }) => {
        workspace.install(import.meta.resolve('@rasm/nx-swift/package.json')).write({
            'standalone/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Standalone", targets: [.executableTarget(name: "cli"), .testTarget(name: "CliTests", dependencies: ["cli"])])\n`,
            'standalone/Sources/cli/main.swift': 'print("cli")\n',
            'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n@Test func ok() { #expect(true) }\n',
        });

        const before = await workspace.graph(swiftPlugin);
        const [buildBefore, testBefore] = await Promise.all([workspace.hashed({ graph: before, project: 'Standalone', target: 'build' }), workspace.hashed({ graph: before, project: 'Standalone', target: 'test' })]);

        workspace.write({ 'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n@Test func ok() { #expect(1 == 1) }\n' });
        const after = await workspace.graph(swiftPlugin);
        const [buildAfter, testAfter] = await Promise.all([workspace.hashed({ graph: after, project: 'Standalone', target: 'build' }), workspace.hashed({ graph: after, project: 'Standalone', target: 'test' })]);

        expect({
            edges: before.dependencies['Standalone'],
            buildStable: buildAfter === buildBefore,
            testChanged: testAfter !== testBefore,
        }).toStrictEqual({
            edges: [{ source: 'Standalone', target: 'cli', type: 'implicit' }],
            buildStable: true,
            testChanged: true,
        });
    });
});
