import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { NxRuntime } from '@rasm/nx/runtime';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Effect, Formatter, Predicate, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const graphTwice = async (workspace: Workspace) => [await workspace.graph(swiftPlugin), await workspace.graph(swiftPlugin)] as const;
const targetsOf = (edges: readonly { readonly target: string }[] | undefined) => (edges ?? []).map(({ target }) => target).toSorted();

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
    it.for([
        { declaration: 'explicit', folder: 'Sources/Vector', manifest: 'let package = Package(name: "Bridge", targets: [.systemLibrary(name: "Vector", pkgConfig: "lib$vector")])\n' },
        { declaration: 'implicit', folder: '.', manifest: 'let package = Package(name: "Vector", pkgConfig: "lib$vector")\n' },
    ])('preserves the $declaration system library name in both pkg-config input commands', async ({ folder, manifest }, { workspace, swiftpm }) => {
        workspace.write({ ...swiftpm({ 'Package.swift': manifest }), [join(folder, 'module.modulemap')]: 'module Vector [system] { header "vector.h" export * }\n', [join(folder, 'vector.h')]: 'int vector(void);\n' });
        workspace.commands({ 'pkg-config': String.raw`printf "%s\n" "$@"` }, { folder: 'node_modules/.bin' });
        const { targets } = await NxRuntime(Effect.flatMap(SwiftPackage.open({ workspaceRoot: workspace.root, cacheRoot: '.cache', answers: (spec) => Plugin.answers(workspace.root, spec) }, ['Package.swift']), (reader) => reader.read('Package.swift')));
        const commands = targets.flatMap(({ inputs }) => inputs.flatMap((input) => (Predicate.hasProperty(input, 'runtime') ? [input.runtime] : [])));
        const result = await workspace.run('sh', ['-c', commands.join(' && ')]);

        expect(targets.map(({ name, headerRoot }) => [name, headerRoot])).toStrictEqual([['Vector', folder]]);
        expect(result.lines).toStrictEqual(['--modversion', 'lib$vector', '--cflags', '--libs', 'lib$vector']);
    });

    it('reads a package with a remote dependency and no resolved file without resolving or fetching it', ({ graph, fileWorkspace }) => {
        expect({ inferred: 'Remote' in graph.nodes, fetched: ['packages/remote/Package.resolved', '.cache/swiftpm/packages/remote/.build/checkouts'].filter((path) => existsSync(join(fileWorkspace.root, path))) }).toStrictEqual({ inferred: true, fetched: [] });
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
    ])('links $project to each module it imports or its scheme builds, and to no whole package', ({ project, linked }, { graph }) => {
        expect(targetsOf(graph.dependencies[project])).toStrictEqual(linked);
    });

    it('merges the Swift package and the Xcode project sharing one folder into one project building with both tools', async ({ graph, fileWorkspace }) => {
        const { commands } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Viewer', target: 'build' });

        expect(commands.map(([tool]) => tool)).toStrictEqual(['swift', 'xcodebuild']);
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
        const graphs = await graphTwice(workspace);

        expect(graphs.map(({ dependencies }) => targetsOf(dependencies['Tool']))).toStrictEqual([['Provider-Package'], ['Provider-Package']]);
    });

    it('links an Xcode project whose build file folder holds the output of another project to that project', async ({ workspace, xcode }) => {
        workspace.write({ ...xcode, 'libs/helper/project.json': Formatter.formatJson({ name: 'helper', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/apps/Viewer/Sources/Generated.swift'] } } }), 'apps/Viewer/Sources/Generated.swift': 'public let generated = 1\n' });
        const graphs = await graphTwice(workspace);

        expect(graphs.map(({ dependencies }) => targetsOf(dependencies['Viewer']))).toStrictEqual([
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
        const graphs = await graphTwice(workspace);

        expect(graphs.map(({ dependencies }) => [targetsOf(dependencies['Suite-Package']), targetsOf(dependencies['Studio'])])).toStrictEqual([
            [['Core', 'Studio'], ['Core']],
            [['Core', 'Studio'], ['Core']],
        ]);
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

        expect({ dumps: [cold, warm, edited, dumps()], others: calls().filter((call) => call.startsWith('build ') || call.includes(' describe ') || call.includes('--manifest-cache')), projects: Record.keys(upgraded.nodes).toSorted() }).toStrictEqual({ dumps: [1, 1, 2, 3], others: [], projects: ['Lib', 'Renamed'] });
    });

    it('follows the module declarations, directory entries and environment a manifest reads while reusing its answer on a source edit', async ({ workspace, swiftpm, swift: { calls } }) => {
        vi.stubEnv('NATIVE_DEFINE', undefined);
        workspace.write({
            ...swiftpm({
                'native/Package.swift': `import Foundation
let root = URL(filePath: Context.packageDirectory).appending(path: "Modules")
let files = try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
let suffix = "/module.modulemap"
let targets = try files.filter { $0.hasSuffix(suffix) }.map { map in
    let folder = String(map.dropLast(suffix.count))
    let declaration = try String(contentsOf: root.appending(path: map), encoding: .utf8)
    let name = String(declaration.split(separator: " ")[1])
    let extras = files.filter { $0.hasPrefix(folder + "/") && $0.hasSuffix(".json") }
    let settings = Context.environment["NATIVE_DEFINE"].map { [CSetting.define($0)] } ?? []
    return Target.target(name: name, path: "Modules/" + folder, exclude: extras.map { String($0.dropFirst(folder.count + 1)) }, publicHeadersPath: ".", cSettings: settings + (extras.isEmpty ? [] : [.define("EXTENDED")]))
}
let package = Package(name: "Native", products: [.library(name: "Native", targets: targets.map(\\.name))],
                      dependencies: [.package(url: "https://example.org/remote", from: "1.0.0")], targets: targets)
`,
                'app/Package.swift': 'let package = Package(name: "App", dependencies: [.package(path: "../native")], targets: [.target(name: "App", dependencies: [.product(name: "Native", package: "native")])])\n',
            }),
            'app/Sources/App/App.swift': 'public let value = 1\n',
            'native/Modules/core/module.modulemap': 'module Core {}\n',
            'native/Modules/core/core.c': 'int value = 1;\n',
        });
        const graph = await workspace.graph(swiftPlugin);
        const { commands } = await workspace.targetOptions(runExecutor.options, { graph, project: 'App', target: 'build' });
        const modules = async (files: Record.ReadonlyRecord<string, string | null>) => {
            const { dependencies } = await workspace.write(files).graph(swiftPlugin);
            return targetsOf(dependencies['Native']);
        };
        const defines = async () => {
            const { checks } = await workspace.targetOptions(runExecutor.options, { graph: await workspace.graph(swiftPlugin), project: 'Main', target: 'check--swift' });
            return checks?.flat().filter((flag) => flag.startsWith('-D'));
        };

        expect(commands.flat()).toStrictEqual(expect.arrayContaining(['--force-resolved-versions', '--enable-build-caching', '--manifest-cache', 'none', '--disable-build-manifest-caching']));
        expect(targetsOf(graph.dependencies['Native'])).toStrictEqual(['Core']);
        await expect(modules({ 'native/Modules/core/core.c': 'int value = 2;\n' })).resolves.toStrictEqual(['Core']);
        await expect(modules({ 'native/Modules/core/module.modulemap': 'module Main {}\n' })).resolves.toStrictEqual(['Main']);

        workspace.write({ 'native/Modules/core/extra.json': '{}\n' });

        await expect(defines()).resolves.toStrictEqual(['-DEXTENDED']);
        await expect(modules({ 'native/Modules/other/module.modulemap': 'module Other {}\n', 'native/Modules/other/other.c': 'int other = 1;\n' })).resolves.toStrictEqual(['Main', 'Other']);
        await expect(modules({ 'native/Modules/other/module.modulemap': null })).resolves.toStrictEqual(['Main']);

        vi.stubEnv('NATIVE_DEFINE', 'FAST');

        await expect(defines()).resolves.toStrictEqual(['-DFAST', '-DEXTENDED']);
        expect(calls().filter((call) => call.includes(' dump-package'))).toHaveLength(7);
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

    it('fails the package of a manifest that cannot be read, and reads every other', async ({ workspace, swiftpm }) => {
        workspace.write({ ...swiftpm({ 'proj/Package.swift': library('Proj') }), 'proj/Sources/Lib/Lib.swift': 'public let lib = 1\n' });

        const [error, { name }] = await NxRuntime(
            Effect.flatMap(SwiftPackage.open({ workspaceRoot: workspace.root, cacheRoot: '.cache', answers: (spec) => Plugin.answers(workspace.root, spec) }, ['gone/Package.swift', 'proj/Package.swift']), (reader) => Effect.all([Effect.flip(reader.read('gone/Package.swift')), reader.read('proj/Package.swift')])),
        );

        expect(error.message).toContain('gone/Package.swift');
        expect(name).toBe('Proj');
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
