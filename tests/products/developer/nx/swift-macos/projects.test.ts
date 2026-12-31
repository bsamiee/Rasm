import { mkdirSync, symlinkSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = (edges: readonly { readonly target: string }[] | undefined) => (edges ?? []).map(({ target }) => target).toSorted();

// --- [FIXTURES] ------------------------------------------------------------------------

const library = (name: string) => `let package = Package(name: "${name}", targets: [.target(name: "Lib")])\n`;

// --- [TESTS] ---------------------------------------------------------------------------

describe('edges of packages, workspace schemes, and Xcode projects, alike on cold and warm graphs', () => {
    test('links a product to the package its reference names, aliased or not, hashing the sources of that product alone', async ({ workspace, swiftpm }) => {
        workspace.write({
            ...swiftpm({
                'packages/consumer/Package.swift':
                    'let package = Package(name: "Consumer", dependencies: [.package(name: "MyProvider", path: "../provider-one"), .package(path: "../provider-two"), .package(url: "https://example.org/remote", from: "1.0.0")], targets: [.target(name: "Tool", dependencies: [.product(name: "Shared", package: "MyProvider")]), .target(name: "RemoteTool", dependencies: [.product(name: "Shared", package: "remote")])])\n',
                'packages/provider-one/Package.swift': 'let package = Package(name: "ProviderOne", products: [.library(name: "Shared", targets: ["One"])], targets: [.target(name: "One")])\n',
                'packages/provider-two/Package.swift': 'let package = Package(name: "ProviderTwo", products: [.library(name: "Shared", targets: ["Two"])], targets: [.target(name: "Two")])\n',
            }),
            'packages/consumer/Package.resolved': Formatter.formatJson({ version: 3, pins: [] }),
            'packages/provider-one/Package.resolved': Formatter.formatJson({ version: 3, pins: [] }),
            'packages/consumer/Sources/Tool/Tool.swift': 'import One\npublic let tool = 1\n',
            'packages/consumer/Sources/RemoteTool/RemoteTool.swift': 'public let tool = 2\n',
            'packages/provider-one/Sources/One/One.swift': 'public let one = 1\n',
            'packages/provider-two/Sources/Two/Two.swift': 'public let two = 2\n',
        });
        const cold = await workspace.graph(swiftPlugin);
        const warm = await workspace.graph(swiftPlugin);
        const hashed = cold.nodes['Consumer']?.data.targets?.['build']?.inputs ?? [];

        expect(hashed).toContain('{workspaceRoot}/packages/consumer/Package.resolved');
        expect(hashed).not.toContain('{workspaceRoot}/packages/provider-one/Package.resolved');
        expect({ linked: [cold, warm].map(({ dependencies }) => [linked(dependencies['Tool']), linked(dependencies['RemoteTool'])]), hashed: ['one/Sources/One', 'two/Sources/Two'].filter((folder) => hashed.includes(`{workspaceRoot}/packages/provider-${folder}/**/*`)) }).toStrictEqual({
            linked: [
                [['One'], []],
                [['One'], []],
            ],
            hashed: ['one/Sources/One'],
        });
    });

    test('links a module to the real folder of each system library adapter it imports, following the adapter when its link moves', async ({ workspace, swiftpm }) => {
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

    test('follows each public header category of a compiled library even when the leaves have identical names and bytes', async ({ workspace, swiftpm }) => {
        const categories = ['data', 'geometry', 'graphics'];
        const headers = [...categories, 'alternate'].map((folder) => `native/${folder}/layout.h`);
        workspace.write({
            ...swiftpm({ 'Package.swift': 'let package = Package(name: "Library", targets: [.target(name: "NativeHeaders"), .executableTarget(name: "Reader", dependencies: ["NativeHeaders"]), .executableTarget(name: "Other")])\n' }),
            'Sources/NativeHeaders/headers.c': categories.map((folder) => `#include <${folder}/layout.h>\n`).join(''),
            'Sources/Reader/main.swift': 'import NativeHeaders\n',
            'Sources/Other/main.swift': 'print(1)\n',
            ...Record.fromIterableWith(headers, (path) => [path, 'int value(void);\n']),
        });
        const include = join(workspace.root, 'Sources/NativeHeaders/include');
        mkdirSync(include);
        categories.forEach((name) => symlinkSync(`../../../native/${name}`, join(include, name)));
        const read = async (outputPath = 'dist') => {
            const graph = await workspace.graph(swiftPlugin, { outputPath });
            const task = { graph, project: 'Reader', target: 'install' };
            const { files } = await workspace.planned(task);
            return { files: headers.filter((path) => files.includes(path)), reader: await workspace.hashed(task), other: await workspace.hashed({ ...task, project: 'Other' }) };
        };
        const first = await read();
        workspace.write({ 'native/geometry/layout.h': 'double value(void);\n' });
        const edited = await read();
        unlinkSync(join(include, 'graphics'));
        symlinkSync('../../../native/alternate', join(include, 'graphics'));
        const moved = await read();

        expect(first.files).toStrictEqual(['native/data/layout.h', 'native/geometry/layout.h', 'native/graphics/layout.h']);
        expect(edited.reader).not.toBe(first.reader);
        expect(moved.reader).not.toBe(edited.reader);
        expect([edited.other, moved.other]).toStrictEqual([first.other, first.other]);
        expect(moved.files).toStrictEqual(['native/data/layout.h', 'native/geometry/layout.h', 'native/alternate/layout.h']);
        await expect(read('fresh')).resolves.toMatchObject({ files: moved.files });
    });
});

describe('graphs over earlier graphs', () => {
    test('updates an Xcode container on an edit to its own xcconfig or Info.plist without dumping a package again for an unrelated plist', async ({ workspace, xcode, plist, swift: { calls } }) => {
        const dumps = () => calls().filter((call) => call.includes(' dump-package')).length;
        await workspace.write({ ...xcode, 'unrelated/Dummy.plist': plist({}) }).graph(swiftPlugin);
        const first = dumps();
        await workspace.write({ 'unrelated/Dummy.plist': plist({ CFBundleShortVersionString: '1.0.0' }) }).graph(swiftPlugin);
        const unrelated = dumps();
        const graph = await workspace
            .write({ 'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements\nSPARKLE_FEED_URL = https:/$()/updates.example.com/Viewer/appcast.xml\n', 'apps/Viewer/Support/Info.plist': plist({ SUFeedURL: '$(SPARKLE_FEED_URL)' }) })
            .graph(swiftPlugin, { outputPath: 'dist' });

        expect({ dumps: [first, unrelated], release: graph.nodes['Viewer']?.data.release?.version?.versionActionsOptions }).toStrictEqual({ dumps: [2, 2], release: { manifest: 'Viewer.xcodeproj/project.xcproj', feed: 'https://updates.example.com/Viewer/appcast.xml' } });
    });
});

describe('hosts lacking a tool the plugin reads', () => {
    test('infers no project and warns once, naming each manifest, where swift is absent', async ({ workspace, swiftpm }) => {
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        vi.stubEnv('npm_config_user_agent', undefined);
        workspace.write(swiftpm({ 'proj/Package.swift': library('Proj'), 'other/Package.swift': library('Other') })).commands({}, { folder: 'empty', path: '' });

        const graph = await workspace.graph(swiftPlugin);

        expect({ projects: Record.keys(graph.nodes), warnings: warned.mock.calls }).toStrictEqual({ projects: [], warnings: [['no project from other/Package.swift, proj/Package.swift: no Swift toolchain']] });
    });

    test('reads Xcode projects from their files where xcodebuild is absent', async ({ workspace, scratch, swiftpm, application }) => {
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        const containers = ['apps/Other/Other.xcodeproj', 'apps/Viewer/Viewer.xcodeproj'];
        workspace.commands({ swift: 'unset DEVELOPER_DIR\nPATH="${PATH#*:}" exec swift "$@"' }, { folder: scratch('swift-') });
        vi.stubEnv('DEVELOPER_DIR', join(workspace.root, 'Developer'));
        workspace.write({
            ...swiftpm({ 'apps/Viewer/Package.swift': 'let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Probe", path: "Probe")])\n' }),
            'apps/Viewer/Probe/main.swift': 'print("probe")\n',
            ...Record.fromEntries(containers.flatMap((container) => Record.toEntries(application(container)))),
            'version.plist': '<plist/>',
            'Developer/usr/bin/marker': '',
        });

        const graph = await workspace.graph(swiftPlugin);

        expect({ swift: 'build' in (graph.nodes['Viewer']?.data.targets ?? {}), xcodeOnly: 'Other' in graph.nodes, warnings: warned.mock.calls }).toStrictEqual({ swift: true, xcodeOnly: true, warnings: [] });
    });
});
