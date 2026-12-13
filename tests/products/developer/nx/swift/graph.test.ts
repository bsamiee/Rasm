import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { hashFile } from '@nx/devkit/internal';
import plugin from '@rasm/nx-swift';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Option, Record, Schema } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

vi.mock(import('node:url'), async (actual) => {
    const real = await actual();
    const { dirname: parent, isAbsolute, join: joined, relative } = await import('node:path');
    const analyzerRoot = joined(parent(real.fileURLToPath(import.meta.resolve('@rasm/nx-swift/package.json'))), 'analyzer');
    return {
        ...real,
        fileURLToPath: (url, options) => {
            const at = real.fileURLToPath(url, options);
            return placed.folder === undefined || ![relative(analyzerRoot, at)].some((path) => path !== '' && !path.startsWith('..') && !isAbsolute(path)) ? at : joined(placed.folder, relative(analyzerRoot, at));
        },
    };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const placed = vi.hoisted((): { folder?: string } => ({}));
const BINARY = '.build/out/Products/Release/nx-swift-analyzer';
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
const REBUILD = "nix run '.#ci-apple-setup' -- nx-swift";

// --- [MODELS] --------------------------------------------------------------------------

const Stored = Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Unknown) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const configured = (graph: ProjectGraph) => ['One.xcconfig', 'Two.xcconfig'].filter((at) => graph.nodes['Proj-Package']?.data.targets?.['build']?.inputs?.includes(`{workspaceRoot}/${at}`));

const built = (root: string, place: (folder: string, files: Readonly<Record<string, string>>) => void) => {
    place(join(root, 'core'), {
        'Package.swift': `${Fixture.TOOLS}let package = Package(name: "Analyzer", targets: [.executableTarget(name: "analyzer"), .testTarget(name: "AnalyzerTests")])\n`,
        'Package.resolved': '{ "pins": [], "version": 3 }\n',
        'Sources/analyzer/main.swift': 'print("analyzer")\n',
        'Tests/AnalyzerTests/AnalyzerTests.swift': 'import Testing\n',
        [BINARY]: `#!/bin/sh\ntouch analyzed\nprintf '%s' '{"containers":[],"failures":{}}'\n`,
    });
    place(join(root, 'core'), { [`${BINARY}.hash`]: Formatter.formatJson({ sources: ['core/{Package.swift,Package.resolved,Sources/**/*}'], files: Record.fromIterableWith(['core/Package.swift', 'core/Package.resolved', 'core/Sources/analyzer/main.swift'], (at) => [at, hashFile(join(root, at))]) }) });
};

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
        return { shim, calls, described: () => calls().filter((call) => call.startsWith('package ') && call.includes(' describe ')) };
    })
    .extend('warned', ({}) => vi.spyOn(console, 'warn').mockReturnValue(undefined))
    .extend('core', ({}, { onCleanup }) => {
        onCleanup(() => {
            Option.toArray(Option.fromUndefinedOr(placed.folder)).forEach((folder) => rmSync(folder, { recursive: true, force: true }));
            Reflect.deleteProperty(placed, 'folder');
        });
        return (folder: string, files: Readonly<Record<string, string>>) => {
            Record.toEntries(files).forEach(([at, text]) => {
                mkdirSync(dirname(join(folder, at)), { recursive: true });
                writeFileSync(join(folder, at), text, { mode: 0o755 });
            });
            placed.folder = folder;
        };
    });

describe('graph cache', () => {
    test('describes each package once until manifest or swift toolchain changes, holding last state only', async ({ workspace, swift }) => {
        workspace.write({ 'proj/Package.swift': PACKAGE, 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n' });

        const cold = await workspace.graph(plugin);
        const afterCold = swift.described().length;
        const warm = await workspace.graph(plugin);
        const afterWarm = swift.described().length;
        await workspace.write({ 'proj/Package.swift': PACKAGE.replace('"Proj"', '"Renamed"') }).graph(plugin);
        const afterEdit = swift.described().length;
        swift.shim('upgraded');
        const upgraded = await workspace.graph(plugin);
        const afterUpgrade = swift.described().length;
        const { entries } = Schema.decodeSync(Stored)(readFileSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'rasm-nx-swift.hash'), 'utf-8'));

        expect({ afterCold, afterWarm, afterEdit, afterUpgrade, cold: Record.keys(cold.nodes).toSorted(), warm: Record.keys(warm.nodes).toSorted(), upgraded: Record.keys(upgraded.nodes).toSorted(), stored: Record.size(entries) }).toStrictEqual({
            afterCold: 1,
            afterWarm: 1,
            afterEdit: 2,
            afterUpgrade: 3,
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

    test('runs the analyzer again after an edit to a setting, scheme, plist, or entitlements file the analysis reads, and describes each package once across them', async ({ workspace, swift, core }) => {
        workspace.write({
            'proj/Package.swift': PACKAGE,
            'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n',
            'proj/Configs/Base.xcconfig': 'SWIFT_VERSION = 6.0\n',
            'Fixture.xcworkspace/contents.xcworkspacedata': '<Workspace version="1.0"/>\n',
            'Fixture.xcworkspace/xcshareddata/xcschemes/Lib.xcscheme': SCHEME('Lib'),
        });
        core(`${workspace.root}-core`, { [BINARY]: `#!/bin/sh\nprintf x >> analyzed\nprintf '%s' '{"containers":[],"failures":{}}'\n` });

        const edits: readonly Readonly<Record<string, string>>[] = [
            {},
            {},
            { 'proj/Configs/Base.xcconfig': 'SWIFT_VERSION = 6.4\n' },
            { 'Fixture.xcworkspace/xcshareddata/xcschemes/Lib.xcscheme': SCHEME('Other') },
            { 'proj/Sources/Lib/Info.plist': '<plist version="1.0"><dict/></plist>\n' },
            { 'proj/Sources/Lib/Lib.entitlements': '<plist version="1.0"><dict/></plist>\n' },
        ];

        const counts = await edits.reduce<Promise<readonly (readonly [number, number])[]>>(async (held, edit) => {
            const before = await held;
            await workspace.write(edit).graph(plugin);
            return [...before, [readFileSync(join(workspace.root, 'analyzed'), 'utf-8').length, swift.described().length]];
        }, Promise.resolve([]));

        expect(counts).toStrictEqual([
            [1, 1],
            [1, 1],
            [2, 1],
            [3, 1],
            [4, 1],
            [5, 1],
        ]);
    });

    test('hashes into the Xcode targets of each graph the file XCODE_XCCONFIG_FILE names at that graph, describing no package again where it names another', async ({ workspace, swift }) => {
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
            described: swift.described().length,
        }).toStrictEqual({ first: ['One.xcconfig'], switched: ['Two.xcconfig'], cleared: [], clearedHasRoot: false, described: 1 });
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

describe('Xcode containers the analyzer cannot read', () => {
    test.for([
        { case: 'undecodable project.xcproj', files: { 'Viewer.xcodeproj/project.xcproj': 'not json at all' }, refusal: /^Viewer\.xcodeproj undecodable /u },
        { case: 'project.pbxproj with no project.xcproj beside it', files: { 'Legacy.xcodeproj/project.pbxproj': '// !$*UTF8*$!\n{}\n' }, refusal: /^Legacy\.xcodeproj\/project\.pbxproj: no project\.xcproj beside it$/u },
    ])('refuses $case, naming the container', async ({ files, refusal }, { workspace }) => {
        workspace.write(files);

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(refusal));
    });
});

describe('an analyzer built inside the workspace', () => {
    test('infers a SwiftPM-only workspace even if the unused Xcode analyzer is stale', async ({ workspace, core }) => {
        workspace.write({ 'proj/Package.swift': PACKAGE, 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n' });
        built(workspace.root, core);
        core(join(workspace.root, 'core'), { 'Sources/analyzer/main.swift': 'print("edited")\n' });

        const graph = await workspace.graph(plugin);

        expect([graph.nodes['Proj']?.data.root, existsSync(join(workspace.root, 'analyzed'))]).toStrictEqual(['proj', false]);
    });

    test('reads the containers through it after an edit to a file outside its stamped sources, a test edit included', async ({ workspace, core }) => {
        workspace.write(APPS);
        built(workspace.root, core);
        core(join(workspace.root, 'core'), { 'Tests/AnalyzerTests/AnalyzerTests.swift': 'import Testing\n\n@Test func added() {}\n' });

        await workspace.graph(plugin);

        expect(existsSync(join(workspace.root, 'analyzed'))).toBe(true);
    });

    test.for([
        { case: 'source it was built from changes', files: { 'Sources/analyzer/main.swift': 'print("edited")\n' }, removed: [], named: 'core/Sources/analyzer/main.swift' },
        { case: 'source joins its sources', files: { 'Sources/analyzer/Added.swift': 'let added = 1\n' }, removed: [], named: 'core/Sources/analyzer/Added.swift' },
        { case: 'its stamp is absent', files: {}, removed: [`${BINARY}.hash`], named: `core/${BINARY}.hash` },
    ])('refuses the graph, naming the file and the command that rebuilds the analyzer, where $case', async ({ files, removed, named }, { workspace, core }) => {
        workspace.write(APPS);
        built(workspace.root, core);
        core(join(workspace.root, 'core'), files);
        removed.forEach((at) => rmSync(join(workspace.root, 'core', at)));

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(new RegExp(`^${RegExp.escape(`nx-swift-analyzer: stale (changed ${named}, rebuild ${REBUILD})`)}$`, 'u')));
        expect(existsSync(join(workspace.root, 'analyzed'))).toBe(false);
    });
});

describe('hosts lacking a tool the plugin reads', () => {
    test('presents no project and warns once where swift is absent', async ({ workspace, warned }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        workspace.write({ 'proj/Package.swift': PACKAGE, 'other/Package.swift': PACKAGE.replace('"Proj"', '"Other"') });
        Workspace.replacePath(join(workspace.root, 'empty'), {});

        const graph = await workspace.graph(plugin);

        expect({ projects: Record.keys(graph.nodes), warnings: warned.mock.calls }).toStrictEqual({ projects: [], warnings: [['no project from other/Package.swift, proj/Package.swift: no Swift toolchain']] });
    });

    test.for([
        { case: 'is absent', files: {}, ran: false, reason: `nx-swift-analyzer absent, ${REBUILD} builds and stamps it` },
        {
            case: 'reports in a form the plugin does not read',
            files: { [BINARY]: `#!/bin/sh\ntouch analyzed\nprintf '%s' '{"containers":[{"configurations":[],"inputs":[],"path":"apps/Other/Other.xcodeproj","projects":[],"schemes":[]}],"failures":{}}'\n` },
            ran: true,
            reason: `nx-swift-analyzer report unreadable, ${REBUILD} builds and stamps it: Missing key`,
        },
    ])('keeps the Swift targets of each project, compiles nothing, and warns once naming the command where the analyzer $case', async ({ files, ran, reason }, { workspace, swift, warned, core }) => {
        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', undefined);
        workspace.write(APPS);
        core(`${workspace.root}-core`, files);

        const graph = await workspace.graph(plugin);

        const viewer = graph.nodes['Viewer']?.data;

        expect({
            swiftTargets: 'build' in (viewer?.targets ?? {}),
            technologies: viewer?.metadata?.technologies,
            xcodeOnly: 'Other' in graph.nodes,
            compiles: swift.calls().filter((call) => call.startsWith('build') && !call.includes('--show-bin-path')),
            ran: existsSync(join(workspace.root, 'analyzed')),
            warnings: warned.mock.calls,
        }).toStrictEqual({
            swiftTargets: true,
            technologies: ['swift'],
            xcodeOnly: false,
            compiles: [],
            ran,
            warnings: [[expect.stringMatching(new RegExp(`^no Xcode target from ${CONTAINERS}: ${RegExp.escape(reason)}`, 'u'))]],
        });

        vi.stubEnv('NX_SWIFT_REQUIRE_PROJECT_GRAPH', 'true');

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(new RegExp(RegExp.escape(reason), 'u')));
    });
});
