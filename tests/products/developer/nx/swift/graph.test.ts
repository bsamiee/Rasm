import { existsSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-swift';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGE = `${Fixture.TOOLS}let package = Package(name: "Proj", products: [.library(name: "Lib", targets: ["Lib"])], targets: [.target(name: "Lib")])\n`;
const PROJECT = (name: string) =>
    `{ "default-configuration": "Release", "configurations": [ "Debug", "Release" ], "localizations": { "development": "en", "supported": [ "Base" ] }, "files": [ { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/${name}.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] } ], "targets": [ { "name": "${name}", "id": "A10000000000000000000002", "product": "Products/${name}.app", "product-type": "application", "build-phases": [ "compile-sources" ] } ], "build-settings": { "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx" } }\n`;
const SCHEME = (name: string) =>
    `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForArchiving="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="${name}.app" BlueprintName="${name}" ReferencedContainer="container:${name}.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`;
const APPS = {
    'apps/Viewer/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Viewer", platforms: [.macOS(.v27)], targets: [.executableTarget(name: "Probe", path: "Probe")])\n`,
    'apps/Viewer/Probe/main.swift': 'print("probe")\n',
    'apps/Viewer/Viewer.xcodeproj/project.xcproj': PROJECT('Viewer'),
    'apps/Viewer/Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': SCHEME('Viewer'),
    'apps/Other/Other.xcodeproj/project.xcproj': PROJECT('Other'),
    'apps/Other/Other.xcodeproj/xcshareddata/xcschemes/Other.xcscheme': SCHEME('Other'),
};
const PACKAGED = (target: string) =>
    `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7"><BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${target}" BuildableName="${target}" BlueprintName="${target}" ReferencedContainer="container:"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>\n`;
const CONTAINERS = String.raw`apps/Other/Other\.xcodeproj/project\.xcproj, apps/Viewer/Viewer\.xcodeproj/project\.xcproj`;

// --- [MODELS] --------------------------------------------------------------------------

const Stored = Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Unknown) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const configured = (graph: ProjectGraph) => ['One.xcconfig', 'Two.xcconfig'].filter((at) => graph.nodes['Proj-Package']?.data.targets?.['build']?.inputs?.includes(`{workspaceRoot}/${at}`));

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('swift', ({ workspace }, { onCleanup }) => {
        const folder = `${workspace.root}-swift`;
        const shim = (stamp: string) => {
            Workspace.prependPath(folder, { swift: `# ${stamp}\nprintf '%s\\n' "$*" >> ${folder}/calls.log\nPATH="\${PATH#*:}"\nexec swift "$@"` });
        };
        shim('first');
        onCleanup(() => {
            rmSync(folder, { recursive: true, force: true });
        });
        const calls = () => (existsSync(join(folder, 'calls.log')) ? readFileSync(join(folder, 'calls.log'), 'utf-8').split('\n').filter(Boolean) : []);
        return {
            shim,
            calls,
            compiles: () => calls().filter((call) => call.startsWith('build ')),
            dumped: () => calls().filter((call) => call.startsWith('package ') && call.includes(' dump-package')),
            described: () => calls().filter((call) => call.startsWith('package ') && call.includes(' describe ')),
        };
    })
    .extend('warned', ({}) => vi.spyOn(console, 'warn').mockReturnValue(undefined));

describe('graph cache', () => {
    test('dumps each package once until manifest or swift toolchain changes, never spawning describe or swift build --help', async ({ workspace, swift }) => {
        workspace.write({ 'proj/Package.swift': PACKAGE, 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n' });

        const cold = await workspace.graph(plugin);
        const afterCold = swift.dumped().length;
        const warm = await workspace.graph(plugin);
        const afterWarm = swift.dumped().length;
        await workspace.write({ 'proj/Package.swift': PACKAGE.replace('"Proj"', '"Renamed"') }).graph(plugin);
        const afterEdit = swift.dumped().length;
        swift.shim('upgraded');
        const upgraded = await workspace.graph(plugin);
        const afterUpgrade = swift.dumped().length;
        const { entries } = Schema.decodeSync(Stored)(readFileSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'rasm-nx-swift.hash'), 'utf-8'));

        expect({
            afterCold,
            afterWarm,
            afterEdit,
            afterUpgrade,
            described: swift.described().length,
            compiles: swift.compiles().length,
            cold: Record.keys(cold.nodes).toSorted(),
            warm: Record.keys(warm.nodes).toSorted(),
            upgraded: Record.keys(upgraded.nodes).toSorted(),
            stored: Record.size(entries),
        }).toStrictEqual({
            afterCold: 1,
            afterWarm: 1,
            afterEdit: 2,
            afterUpgrade: 3,
            described: 0,
            compiles: 0,
            cold: ['Lib', 'Proj'],
            warm: ['Lib', 'Proj'],
            upgraded: ['Lib', 'Renamed'],
            stored: 1,
        });
    });

    test('drops the projects of a package whose manifest is deleted after a first graph', async ({ workspace }) => {
        workspace.write({ 'proj/Package.swift': PACKAGE, 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n', 'other/Package.swift': `${Fixture.TOOLS}let package = Package(name: "Other", targets: [.target(name: "Kept")])\n`, 'other/Sources/Kept/Kept.swift': 'public let kept = 1\n' });

        const whole = await workspace.graph(plugin);
        const deleted = await workspace.remove('other/Package.swift').graph(plugin);

        expect({ whole: Record.keys(whole.nodes).toSorted(), deleted: Record.keys(deleted.nodes).toSorted() }).toStrictEqual({ whole: ['Kept', 'Lib', 'Other', 'Proj'], deleted: ['Lib', 'Proj'] });
    });

    test('updates Xcode container graph on edits to its own xcconfig and scheme without re-dumping packages or invalidating on unrelated plists', async ({ workspace, swift }) => {
        Fixture.modular(workspace, { 'unrelated/Dummy.plist': Fixture.PLIST });

        const first = await workspace.graph(plugin);
        const dumpsAfterFirst = swift.dumped().length;
        const second = await workspace.write({ 'unrelated/Dummy.plist': Fixture.VERSIONED }).graph(plugin);
        const dumpsAfterUnrelated = swift.dumped().length;
        const afterXcconfig = await workspace
            .write({
                'apps/Viewer/Configs/Signing.xcconfig': 'CODE_SIGN_ENTITLEMENTS = Support/$(TARGET_NAME).entitlements\nSPARKLE_FEED_URL = https:/$()/updates.example.com/Viewer/appcast.xml\n',
                'apps/Viewer/Support/Info.plist': Fixture.FEED_PLIST,
            })
            .graph(plugin, { outputPath: 'dist' });

        expect({
            dumpsAfterFirst,
            dumpsAfterUnrelated,
            stableNodes: Record.keys(second.nodes).toSorted(),
            firstNodes: Record.keys(first.nodes).toSorted(),
            updatedFeed: afterXcconfig.nodes['Viewer']?.data.release?.version?.versionActionsOptions,
            described: swift.described().length,
        }).toStrictEqual({
            dumpsAfterFirst: 2,
            dumpsAfterUnrelated: 2,
            stableNodes: Record.keys(first.nodes).toSorted(),
            firstNodes: Record.keys(first.nodes).toSorted(),
            updatedFeed: { manifest: 'Viewer.xcodeproj/project.xcproj', feed: 'https://updates.example.com/Viewer/appcast.xml' },
            described: 0,
        });
    });

    test('hashes into the Xcode targets of each graph the file XCODE_XCCONFIG_FILE names at that graph, dumping no package again where it names another', async ({ workspace, swift }) => {
        workspace.write({
            'Package.swift': PACKAGE,
            'Sources/Lib/Lib.swift': 'public let lib = 1\n',
            'One.xcconfig': '',
            'Two.xcconfig': '',
            'Fixture.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/></Workspace>\n',
            'Fixture.xcworkspace/xcshareddata/xcschemes/Proj-Package.xcscheme': PACKAGED('Lib'),
        });

        vi.stubEnv('XCODE_XCCONFIG_FILE', join(workspace.root, 'One.xcconfig'));
        const first = await workspace.graph(plugin);
        await workspace.graph(plugin);
        vi.stubEnv('XCODE_XCCONFIG_FILE', 'Two.xcconfig');
        const switched = await workspace.graph(plugin);
        vi.stubEnv('XCODE_XCCONFIG_FILE', '');
        const cleared = await workspace.graph(plugin);

        expect({
            first: configured(first),
            switched: configured(switched),
            cleared: configured(cleared),
            clearedHasRoot: cleared.nodes['Proj-Package']?.data.targets?.['build']?.inputs?.includes('{workspaceRoot}'),
            dumped: swift.dumped().length,
        }).toStrictEqual({ first: ['One.xcconfig'], switched: ['Two.xcconfig'], cleared: [], clearedHasRoot: false, dumped: 1 });
    });

    test('invalidates a cached SwiftPM package node when a new workspace scheme adopts it', async ({ workspace }) => {
        workspace.write({ 'Package.swift': PACKAGE, 'Sources/Lib/Lib.swift': 'public let lib = 1\n' });
        const standalone = await workspace.graph(plugin);

        const adopted = await workspace
            .write({
                'Fixture.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="group:"/></Workspace>\n',
                'Fixture.xcworkspace/xcshareddata/xcschemes/Proj-Package.xcscheme': PACKAGED('Lib'),
            })
            .graph(plugin);

        expect({ standalone: Record.keys(standalone.nodes).toSorted(), adopted: Record.keys(adopted.nodes).toSorted() }).toStrictEqual({
            standalone: ['Lib', 'Proj'],
            adopted: ['Lib', 'Proj-Package'],
        });
    });

    test('refuses a manifest swift package dump-package rejects on every graph, naming the package and the exit', async ({ workspace, swift }) => {
        workspace.write({ 'broken/Package.swift': `${Fixture.TOOLS}let package = Package(name: \n` });
        const refusal = /^swift package --package-path broken .*dump-package exited 1/u;

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(refusal));
        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(refusal));
        expect(swift.calls().filter((call) => call.includes(' dump-package'))).toHaveLength(2);
    });
});

describe('Xcode containers the pure TypeScript parser cannot read', () => {
    test.for([
        { case: 'undecodable project.xcproj', files: { 'Viewer.xcodeproj/project.xcproj': 'not json at all' }, refusal: /^Viewer\.xcodeproj undecodable /u },
        { case: 'project.pbxproj with no project.xcproj beside it', files: { 'Legacy.xcodeproj/project.pbxproj': '// !$*UTF8*$!\n{}\n' }, refusal: /^Legacy\.xcodeproj\/project\.pbxproj: no project\.xcproj beside it$/u },
    ])('refuses $case, naming the container', async ({ files, refusal }, { workspace }) => {
        workspace.write(files);

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(refusal));
    });
});

describe('hosts lacking a tool the plugin reads', () => {
    test('preserves filesystem errors when probing xcodebuild', async ({ workspace }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('DEVELOPER_DIR', join(workspace.root, 'Developer'));
        workspace.write({ 'App.xcodeproj/project.xcproj': PROJECT('App'), 'version.plist': '<plist/>', 'Developer/usr/bin/marker': '' });
        symlinkSync('xcodebuild', join(workspace.root, 'Developer/usr/bin/xcodebuild'));

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(/ELOOP|too many levels of symbolic links/iu));
    });

    test('presents no project and warns once where swift is absent', async ({ workspace, warned }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('npm_config_user_agent', undefined);
        workspace.write({ 'proj/Package.swift': PACKAGE, 'other/Package.swift': PACKAGE.replace('"Proj"', '"Other"') });
        Workspace.replacePath(join(workspace.root, 'empty'), {});

        const graph = await workspace.graph(plugin);

        expect({ projects: Record.keys(graph.nodes), warnings: warned.mock.calls }).toStrictEqual({ projects: [], warnings: [['no project from other/Package.swift, proj/Package.swift: no Swift toolchain']] });
    });

    test('keeps the Swift targets of each project and warns once where xcodebuild is absent', async ({ workspace, warned }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        vi.stubEnv('DEVELOPER_DIR', join(workspace.root, 'Developer'));
        workspace.write({ ...APPS, 'version.plist': '<plist/>', 'Developer/usr/bin/marker': '' });

        const graph = await workspace.graph(plugin);
        const viewer = graph.nodes['Viewer']?.data;

        expect({
            swiftTargets: 'build' in (viewer?.targets ?? {}),
            technologies: viewer?.metadata?.technologies,
            xcodeOnly: 'Other' in graph.nodes,
            warnings: warned.mock.calls,
        }).toStrictEqual({
            swiftTargets: true,
            technologies: ['swift'],
            xcodeOnly: false,
            warnings: [[expect.stringMatching(new RegExp(`^no Xcode target from ${CONTAINERS}: xcodebuild absent`, 'u'))]],
        });

        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', 'true');

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(/xcodebuild absent/u));
    });
});
