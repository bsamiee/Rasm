import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, symlinkSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = (edges: readonly { readonly target: string }[] | undefined) => (edges ?? []).map(({ target }) => target).toSorted();

// --- [FIXTURES] ------------------------------------------------------------------------

const library = (name: string) => `let package = Package(name: "${name}", targets: [.target(name: "Lib")])\n`;

const it = test
    .extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
        fileWorkspace
            .write({
                ...xcode,
                ...swiftpm({
                    'packages/kit/Package.swift': 'let package = Package(name: "KitPackage", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit")])\n',
                    'packages/consumer/Package.swift': 'let package = Package(name: "Consumer", dependencies: [.package(path: "../kit")], targets: [.executableTarget(name: "Consumer", dependencies: [.product(name: "Kit", package: "kit")])])\n',
                    'packages/remote/Package.swift':
                        'let package = Package(name: "Remote", dependencies: [.package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")], targets: [.executableTarget(name: "Remote", dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")])])\n',
                    'x; touch pwned/Package.swift': 'let package = Package(name: "Shell", products: [.library(name: "Quoted", targets: ["Quoted"])], targets: [.target(name: "Quoted")])\n',
                }),
                'packages/kit/Sources/Kit/Kit.swift': 'public let kit = "kit"\n',
                'packages/consumer/Sources/Consumer/main.swift': 'import Kit\nprint(kit)\n',
                'packages/remote/Sources/Remote/main.swift': 'print("remote")\n',
                'x; touch pwned/Sources/Quoted/Quoted.swift': 'public let quoted = 1\n',
            })
            .graph(swiftPlugin, { outputPath: 'dist' }),
    )
    .extend('swift', ({ workspace, scratch }) => {
        const folder = scratch('swift-');
        const shim = (toolchain: string) => workspace.commands({ swift: `# ${toolchain}\nprintf '%s\\n' "$*" >> '${folder}/calls.log'\nPATH="\${PATH#*:}"\nexec swift "$@"` }, { folder });
        shim('first');
        return { shim, calls: () => (existsSync(join(folder, 'calls.log')) ? readFileSync(join(folder, 'calls.log'), 'utf-8').split('\n').filter(Boolean) : []) };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('projects from SwiftPM manifests', () => {
    it('reads a package with a remote dependency and no resolved file without resolving or fetching it', ({ graph, fileWorkspace }) => {
        expect({ inferred: 'Remote' in graph.nodes, fetched: ['packages/remote/Package.resolved', '.cache/swiftpm/packages/remote/.build/checkouts'].filter((at) => existsSync(join(fileWorkspace.root, at))) }).toStrictEqual({ inferred: true, fetched: [] });
    });

    it('infers one project per package, the workspace scheme building it naming and holding it, and one per module other than a test at the module folder', ({ graph }) => {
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
            'Tool@apps/Tool',
            'Viewer@apps/Viewer',
        ]);
    });

    it.for([
        { project: 'Consumer', linked: ['Kit'] },
        { project: 'Middle', linked: ['Core'] },
        { project: 'Tool', linked: ['Middle'] },
        { project: 'Fixture-Package', linked: ['Core', 'Loose', 'Middle', 'Tool'] },
        { project: 'Viewer', linked: ['Middle', 'Probe'] },
    ])('links $project to each module it imports or its scheme builds, and to no whole package', ({ project, linked: expected }, { graph }) => {
        expect(linked(graph.dependencies[project])).toStrictEqual(expected);
    });

    it('merges the Swift package and the Xcode project sharing one folder into one project building with both tools', async ({ graph, fileWorkspace }) => {
        const { runs } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Viewer', target: 'build' });

        expect(runs.map((argv) => argv.find((word) => word === 'swift' || word === 'xcodebuild'))).toStrictEqual(['swift', 'xcodebuild']);
    });

    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ graph, fileWorkspace }) => {
        expect({ unportable: Workspace.unportable(graph), machine: Formatter.formatJson(graph).includes(fileWorkspace.root) }).toStrictEqual({ unportable: [], machine: false });
    });
});

describe('edges of packages, workspace schemes, and Xcode projects, alike on cold and warm graphs', () => {
    it('links a module using a product named apart from its package to the workspace scheme holding that package', async ({ workspace, swiftpm, scheme }) => {
        workspace.write({
            ...swiftpm({
                'packages/provider/Package.swift': 'let package = Package(name: "Provider", products: [.library(name: "Shared", targets: ["Provider"])], targets: [.target(name: "Provider")])\n',
                'packages/consumer/Package.swift': 'let package = Package(name: "Consumer", dependencies: [.package(path: "../provider")], targets: [.executableTarget(name: "Tool", dependencies: [.product(name: "Shared", package: "provider")])])\n',
            }),
            'packages/provider/Sources/Provider/Provider.swift': 'public let shared = 1\n',
            'packages/consumer/Sources/Tool/main.swift': 'import Provider\nprint(shared)\n',
            ...scheme('PackageOwner.xcworkspace', 'Provider', { builds: ['Provider'], folder: 'packages/provider' }),
        });
        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);

        expect([cold, warm].map(({ dependencies }) => linked(dependencies['Tool']))).toStrictEqual([['Provider-Package'], ['Provider-Package']]);
    });

    it('links a product to the package its reference names, aliased or not, hashing the sources of that product alone', async ({ workspace, swiftpm }) => {
        workspace.write({
            ...swiftpm({
                'packages/consumer/Package.swift':
                    'let package = Package(name: "Consumer", dependencies: [.package(name: "MyProvider", path: "../provider-one"), .package(path: "../provider-two"), .package(url: "https://example.org/remote", from: "1.0.0")], targets: [.target(name: "Tool", dependencies: [.product(name: "Shared", package: "MyProvider")]), .target(name: "RemoteTool", dependencies: [.product(name: "Shared", package: "remote")])])\n',
                'packages/provider-one/Package.swift': 'let package = Package(name: "ProviderOne", products: [.library(name: "Shared", targets: ["One"])], targets: [.target(name: "One")])\n',
                'packages/provider-two/Package.swift': 'let package = Package(name: "ProviderTwo", products: [.library(name: "Shared", targets: ["Two"])], targets: [.target(name: "Two")])\n',
            }),
            'packages/consumer/Sources/Tool/Tool.swift': 'import One\npublic let tool = 1\n',
            'packages/consumer/Sources/RemoteTool/RemoteTool.swift': 'public let tool = 2\n',
            'packages/provider-one/Sources/One/One.swift': 'public let one = 1\n',
            'packages/provider-two/Sources/Two/Two.swift': 'public let two = 2\n',
        });
        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);
        const hashed = cold.nodes['Consumer']?.data.targets?.['build']?.inputs ?? [];

        expect({ linked: [cold, warm].map(({ dependencies }) => [linked(dependencies['Tool']), linked(dependencies['RemoteTool'])]), hashed: ['one/Sources/One', 'two/Sources/Two'].filter((folder) => hashed.includes(`{workspaceRoot}/packages/provider-${folder}/**/*`)) }).toStrictEqual({
            linked: [
                [['One'], []],
                [['One'], []],
            ],
            hashed: ['one/Sources/One'],
        });
    });

    it('links an Xcode project whose build file folder holds the output of another project to that project', async ({ workspace, xcode }) => {
        workspace.write({ ...xcode, 'libs/helper/project.json': Formatter.formatJson({ name: 'helper', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/apps/Viewer/Sources/Generated.swift'] } } }), 'apps/Viewer/Sources/Generated.swift': 'public let generated = 1\n' });
        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);

        expect([cold, warm].map(({ dependencies }) => linked(dependencies['Viewer']))).toStrictEqual([
            ['Middle', 'Probe', 'helper'],
            ['Middle', 'Probe', 'helper'],
        ]);
    });

    it('links a workspace scheme to the package targets of an application it builds, and the application to its package product, with no edge back', async ({ workspace, swiftpm, scheme, application, plist }) => {
        workspace.write({
            ...swiftpm({
                'Package.swift':
                    'let package = Package(name: "Suite", platforms: [.macOS(.v27)], products: [.library(name: "Core", targets: ["Core"]), .library(name: "Studio", targets: ["Studio"])], targets: [.target(name: "Core", path: "libs/Core"), .target(name: "Studio", dependencies: ["Core"], path: "apps/Studio", exclude: ["Studio.xcodeproj", "Info.plist"]), .testTarget(name: "CoreTests", dependencies: ["Core"], path: "tests/CoreTests")])\n',
            }),
            'libs/Core/Core.swift': 'public let core = 1\n',
            'apps/Studio/Studio.swift': 'import Core\npublic let studio = core\n',
            'apps/Studio/Info.plist': plist({}),
            'tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n@Test func core() { #expect(core == 1) }\n',
            ...application('apps/Studio/Studio.xcodeproj', { project: { packages: [{ kind: 'local', path: '../..' }] }, target: { 'build-settings': { INFOPLIST_FILE: '$(SRCROOT)/Info.plist' }, 'package-product-members': [{ package: '..', 'product-name': 'Studio', 'build-phase': { 'build-phase': 'frameworks' } }] } }),
            ...scheme('Suite.xcworkspace', 'Suite', { builds: ['Core', 'Studio'], projects: ['apps/Studio/Studio.xcodeproj'] }),
        });
        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);

        expect([cold, warm].map(({ dependencies }) => [linked(dependencies['Suite-Package']), linked(dependencies['Studio'])])).toStrictEqual([
            [['Core', 'Studio'], ['Core']],
            [['Core', 'Studio'], ['Core']],
        ]);
    });

    it('links a module to the real folder of each system library adapter it imports, following the adapter when its link moves', async ({ workspace, swiftpm }) => {
        workspace.write({
            ...swiftpm({
                'Package.swift':
                    'let package = Package(name: "Bridge", platforms: [.macOS(.v27)], targets: [.target(name: "Projection", dependencies: ["AliasABI", "NativeHeaders"], path: "Sources/Projection", exclude: ["include"]), .systemLibrary(name: "StandaloneABI", path: "Sources/Projection/include"), .systemLibrary(name: "AliasABI", path: "Adapters/StandaloneABI"), .systemLibrary(name: "NativeHeaders", path: "Adapters/NativeHeaders")])\n',
            }),
            'Sources/Projection/Projection.swift': 'public let projection = 1\n',
            'Sources/Projection/include/module.modulemap': 'module StandaloneABI { header "standalone.h" export * }\n',
            'Sources/Projection/include/standalone.h': 'int standalone_value(void);\n',
            ...Record.fromEntries(
                ['layout', 'alternate'].flatMap((folder) => [
                    [`native/${folder}/project.json`, Formatter.formatJson({ name: `${folder}-native` })],
                    [`native/${folder}/CMakeLists.txt`, `add_library(${folder}-native INTERFACE)\n`],
                    [`native/${folder}/module.modulemap`, 'module NativeHeaders { header "native.h" export * }\n'],
                    [`native/${folder}/native.h`, 'int layout_value(void);\n'],
                ]),
            ),
        });
        mkdirSync(join(workspace.root, 'Adapters'));
        symlinkSync('../Sources/Projection/include', join(workspace.root, 'Adapters/StandaloneABI'));
        symlinkSync('../native/layout', join(workspace.root, 'Adapters/NativeHeaders'));
        const graph = await workspace.graph(swiftPlugin);
        unlinkSync(join(workspace.root, 'Adapters/NativeHeaders'));
        symlinkSync('../native/alternate', join(workspace.root, 'Adapters/NativeHeaders'));
        const relinked = await workspace.graph(swiftPlugin);

        expect({
            linked: [graph, relinked].map(({ dependencies }) => linked(dependencies['Projection'])),
            adapters: ['AliasABI', 'NativeHeaders'].filter((name) => name in graph.nodes),
            hashed: [graph, relinked].map(({ nodes }) => (nodes['Bridge']?.data.targets?.['build']?.inputs ?? []).filter((input) => input === '{workspaceRoot}/native/layout/**/*' || input === '{workspaceRoot}/native/alternate/**/*')),
        }).toStrictEqual({
            linked: [
                ['StandaloneABI', 'layout-native'],
                ['StandaloneABI', 'alternate-native'],
            ],
            adapters: [],
            hashed: [['{workspaceRoot}/native/layout/**/*'], ['{workspaceRoot}/native/alternate/**/*']],
        });
    });
});

describe('graphs over earlier graphs', () => {
    it('dumps each package once until its manifest or the swift toolchain changes, running neither swift package describe nor swift build', async ({ workspace, swiftpm, swift: { shim, calls } }) => {
        const dumps = () => calls().filter((call) => call.startsWith('package ') && call.includes(' dump-package')).length;
        await workspace.write({ ...swiftpm({ 'proj/Package.swift': library('Proj') }), 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n' }).graph(swiftPlugin);

        expect(calls().filter((call) => call.includes(' dump-package'))).toStrictEqual([expect.stringContaining('--scratch-path .cache/swiftpm/proj/.build')]);
        expect(existsSync(join(workspace.root, 'proj', '.build'))).toBe(false);

        const cold = dumps();
        await workspace.graph(swiftPlugin);
        const warm = dumps();
        await workspace.write(swiftpm({ 'proj/Package.swift': library('Renamed') })).graph(swiftPlugin);
        const edited = dumps();
        shim('upgraded');
        const upgraded = await workspace.graph(swiftPlugin);

        expect({ dumps: [cold, warm, edited, dumps()], others: calls().filter((call) => call.startsWith('build ') || call.includes(' describe ')), projects: Record.keys(upgraded.nodes).toSorted() }).toStrictEqual({ dumps: [1, 1, 2, 3], others: [], projects: ['Lib', 'Renamed'] });
    });

    it('updates an Xcode container on an edit to its own xcconfig or Info.plist without dumping a package again for an unrelated plist', async ({ workspace, xcode, plist, swift: { calls } }) => {
        const dumps = () => calls().filter((call) => call.includes(' dump-package')).length;
        await workspace.write({ ...xcode, 'unrelated/Dummy.plist': plist({}) }).graph(swiftPlugin);
        const first = dumps();
        await workspace.write({ 'unrelated/Dummy.plist': plist({ CFBundleShortVersionString: '1.0.0' }) }).graph(swiftPlugin);
        const unrelated = dumps();
        const fed = await workspace
            .write({ 'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements\nSPARKLE_FEED_URL = https:/$()/updates.example.com/Viewer/appcast.xml\n', 'apps/Viewer/Support/Info.plist': plist({ SUFeedURL: '$(SPARKLE_FEED_URL)' }) })
            .graph(swiftPlugin, { outputPath: 'dist' });

        expect({ dumps: [first, unrelated], release: fed.nodes['Viewer']?.data.release?.version?.versionActionsOptions }).toStrictEqual({ dumps: [2, 2], release: { manifest: 'Viewer.xcodeproj/project.xcproj', feed: 'https://updates.example.com/Viewer/appcast.xml' } });
    });

    it('drops the projects of a package whose manifest is deleted after a first graph', async ({ workspace, swiftpm }) => {
        workspace.write({ ...swiftpm({ 'proj/Package.swift': library('Proj'), 'other/Package.swift': 'let package = Package(name: "Other", targets: [.target(name: "Kept")])\n' }), 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n', 'other/Sources/Kept/Kept.swift': 'public let kept = 1\n' });
        const whole = await workspace.graph(swiftPlugin);
        const deleted = await workspace.write({ 'other/Package.swift': null }).graph(swiftPlugin);

        expect([whole, deleted].map(({ nodes }) => Record.keys(nodes).toSorted())).toStrictEqual([
            ['Kept', 'Lib', 'Other', 'Proj'],
            ['Lib', 'Proj'],
        ]);
    });

    it('moves a package into the workspace scheme that comes to build it', async ({ workspace, swiftpm, scheme }) => {
        const standalone = await workspace.write({ ...swiftpm({ 'Package.swift': library('Proj') }), 'Sources/Lib/Lib.swift': 'public let lib = 1\n' }).graph(swiftPlugin);
        const adopted = await workspace.write(scheme('Fixture.xcworkspace', 'Proj', { builds: ['Lib'] })).graph(swiftPlugin);

        expect([standalone, adopted].map(({ nodes }) => Record.keys(nodes).toSorted())).toStrictEqual([
            ['Lib', 'Proj'],
            ['Lib', 'Proj-Package'],
        ]);
    });

    it('refuses a manifest swift package dump-package rejects on every graph, naming the package and the exit', async ({ workspace, swiftpm, swift: { calls } }) => {
        const refusal = matchError(/^swift package --package-path broken .*dump-package exited 1/v);
        workspace.write(swiftpm({ 'broken/Package.swift': 'let package = Package(name: \n' }));

        await expect(workspace.graph(swiftPlugin)).rejects.toSatisfy(refusal);
        await expect(workspace.graph(swiftPlugin)).rejects.toSatisfy(refusal);
        expect(calls().filter((call) => call.includes(' dump-package'))).toHaveLength(2);
    });
});

describe('Xcode containers the plugin cannot read', () => {
    it.for([
        { case: 'an undecodable project.xcproj', files: { 'Viewer.xcodeproj/project.xcproj': 'not json at all' }, refusal: /^Viewer\.xcodeproj undecodable /v },
        { case: 'a project.pbxproj with no project.xcproj beside it', files: { 'Legacy.xcodeproj/project.pbxproj': '// !$*UTF8*$!\n{}\n' }, refusal: /^Legacy\.xcodeproj\/project\.pbxproj: no project\.xcproj beside it$/v },
    ])('refuses $case, naming the container', async ({ files, refusal }, { workspace }) => {
        await expect(workspace.write(files).graph(swiftPlugin)).rejects.toSatisfy(matchError(refusal));
    });
});

describe('hosts lacking a tool the plugin reads', () => {
    it('keeps the filesystem error of a looping xcodebuild link', async ({ workspace, application }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('DEVELOPER_DIR', join(workspace.root, 'Developer'));
        workspace.write({ ...application('App.xcodeproj'), 'version.plist': '<plist/>', 'Developer/usr/bin/marker': '' });
        symlinkSync('xcodebuild', join(workspace.root, 'Developer/usr/bin/xcodebuild'));

        await expect(workspace.graph(swiftPlugin)).rejects.toSatisfy(matchError(/eloop|too many levels of symbolic links/iv));
    });

    it('infers no project and warns once, naming each manifest, where swift is absent', async ({ workspace, swiftpm }) => {
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('npm_config_user_agent', undefined);
        workspace.write(swiftpm({ 'proj/Package.swift': library('Proj'), 'other/Package.swift': library('Other') })).commands({}, { folder: 'empty', path: '' });

        const graph = await workspace.graph(swiftPlugin);

        expect({ projects: Record.keys(graph.nodes), warnings: warned.mock.calls }).toStrictEqual({ projects: [], warnings: [['no project from other/Package.swift, proj/Package.swift: no Swift toolchain']] });
    });

    it('keeps the Swift targets of each project and warns once where xcodebuild is absent, refusing the graph where the Xcode graph is required', async ({ workspace, scratch, swiftpm, application }) => {
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        const containers = ['apps/Other/Other.xcodeproj', 'apps/Viewer/Viewer.xcodeproj'];
        workspace.commands({ swift: `export DEVELOPER_DIR='${execFileSync('xcode-select', ['--print-path'], { encoding: 'utf-8' }).trim()}'\nPATH="\${PATH#*:}"\nexec swift "$@"` }, { folder: scratch('swift-') });
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('DEVELOPER_DIR', join(workspace.root, 'Developer'));
        workspace.write({
            ...swiftpm({ 'apps/Viewer/Package.swift': 'let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Probe", path: "Probe")])\n' }),
            'apps/Viewer/Probe/main.swift': 'print("probe")\n',
            ...Record.fromEntries(containers.flatMap((container) => Record.toEntries(application(container)))),
            'version.plist': '<plist/>',
            'Developer/usr/bin/marker': '',
        });

        const graph = await workspace.graph(swiftPlugin);

        expect({ swift: 'build' in (graph.nodes['Viewer']?.data.targets ?? {}), xcodeOnly: 'Other' in graph.nodes, warnings: warned.mock.calls }).toStrictEqual({
            swift: true,
            xcodeOnly: false,
            warnings: [[expect.stringMatching(new RegExp(`^no Xcode target from ${containers.map((container) => RegExp.escape(join(container, 'project.xcproj'))).join(', ')}: xcodebuild absent`, 'v'))]],
        });

        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', 'true');

        await expect(workspace.graph(swiftPlugin)).rejects.toSatisfy(matchError(/xcodebuild absent/v));
    });
});
