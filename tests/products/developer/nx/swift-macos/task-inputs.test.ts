import { execFileSync } from 'node:child_process';
import { mkdirSync, realpathSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { join, matchesGlob, relative, resolve } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { packExecutor } from '@rasm/nx-swift/executors/pack/executor';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Array, Predicate, Result, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Described = Schema.fromJsonString(Schema.Struct({ targets: Schema.Array(Schema.Struct({ path: Schema.String, sources: Schema.Array(Schema.String) })) }));
const Settings = Schema.Struct({ buildSettings: Schema.Struct({ SRCROOT: Schema.String, INFOPLIST_FILE: Schema.String, CODE_SIGN_ENTITLEMENTS: Schema.String }) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashedBy = (inputs: readonly unknown[] | undefined) => {
    const [included, negated] = Array.partition(
        (inputs ?? []).filter(Predicate.isString).map((input) => input.replace('{workspaceRoot}/', '')),
        (input) => (input.startsWith('!') ? Result.fail(input.slice(1)) : Result.succeed(input)),
    );
    return (file: string) => included.some((input) => matchesGlob(file, input)) && !negated.some((input) => matchesGlob(file, input));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const SHARED = '.config/shared.xcconfig';

const it = test.extend('graph', { scope: 'file' }, async ({ fileWorkspace, xcode }) => {
    vi.stubEnv('XCODE_XCCONFIG_FILE', join(fileWorkspace.root, SHARED));
    const graph = await fileWorkspace.write({ ...xcode, [SHARED]: 'SWIFT_TREAT_WARNINGS_AS_ERRORS = NO\n' }).graph(swiftPlugin, { outputPath: 'dist' });
    vi.unstubAllEnvs();
    return graph;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('inputs of Xcode targets', () => {
    it('hashes each Info.plist and entitlements file xcodebuild resolves for an application in every configuration of its build', async ({ graph, fileWorkspace }) => {
        const { commands } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Viewer', target: 'build' });
        const located = commands
            .filter((argv) => argv.includes('xcodebuild'))
            .map((argv): readonly string[] => argv.slice(argv.indexOf('xcodebuild')))
            .flatMap(([tool = '', ...words]) =>
                ['Debug', 'Release'].flatMap((configuration) => Schema.decodeSync(Settings)(execFileSync(...fileWorkspace.spawned(tool, ['-showBuildSettings', '-json', ...words.with(words.indexOf('-configuration') + 1, configuration)], { encoding: 'utf-8', env: { CFFIXED_USER_HOME: fileWorkspace.root } })))),
            )
            .flatMap(({ buildSettings: { SRCROOT, INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS } }) => [resolve(SRCROOT, INFOPLIST_FILE), resolve(SRCROOT, CODE_SIGN_ENTITLEMENTS)])
            .map((path) => relative(fileWorkspace.root, realpathSync(path)));

        expect({ resolved: Array.dedupe(located).length, unhashed: located.filter((file) => !hashedBy(graph.nodes['Viewer']?.data.targets?.['build']?.inputs)(file)) }).toStrictEqual({ resolved: 3, unhashed: [] });
    });

    it.for([
        ['Viewer', 'build'],
        ['Viewer', 'install'],
        ['Fixture-Package', 'build'],
        ['Fixture-Package', 'test'],
    ] as const)('hashes into %s:%s the file XCODE_XCCONFIG_FILE names, which xcodebuild applies to each target it builds', ([project, target], { graph }) => {
        expect(hashedBy(graph.nodes[project]?.data.targets?.[target]?.inputs)(SHARED)).toBe(true);
    });

    it('hashes into an application the folder of each package target the products it links reach, and of no other target of that package', ({ graph }) => {
        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashedBy(graph.nodes['Viewer']?.data.targets?.['build']?.inputs)(join(folder, 'source.swift')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    it.for(['build', 'test'])('hashes into the %s of a workspace scheme every module folder, tested or not, with the manifest and the resolved file it links to', (target, { graph }) => {
        const hashed = hashedBy(graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs);

        expect(['libs/Core/Core.swift', 'libs/Middle/Middle.swift', 'libs/Loose/Loose.swift', 'apps/Tool/main.swift', 'Package.swift', 'Package.resolved'].filter((file) => !hashed(file))).toStrictEqual([]);
    });

    it('hashes into the Xcode targets of each graph the file XCODE_XCCONFIG_FILE names at that graph, and none where it names nothing', async ({ workspace, swiftpm, scheme }) => {
        workspace.write({ ...swiftpm({ 'Package.swift': 'let package = Package(name: "Proj", targets: [.target(name: "Lib")])\n' }), 'Sources/Lib/Lib.swift': 'public let lib = 1\n', 'One.xcconfig': '', 'Two.xcconfig': '', ...scheme('Fixture.xcworkspace', 'Proj', { builds: ['Lib'] }) });
        const configured = async (xcconfig: string) => {
            vi.stubEnv('XCODE_XCCONFIG_FILE', xcconfig);
            const { nodes } = await workspace.graph(swiftPlugin);
            const hashed = hashedBy(nodes['Proj-Package']?.data.targets?.['build']?.inputs);
            return ['One.xcconfig', 'Two.xcconfig'].filter(hashed);
        };

        expect([await configured(join(workspace.root, 'One.xcconfig')), await configured('Two.xcconfig'), await configured('')]).toStrictEqual([['One.xcconfig'], ['Two.xcconfig'], []]);
    });
});

describe('hashes before and after an edit', () => {
    it('hashes sources, entitlements and versions for their respective tasks even when a dependency excludes the entire product folder', async ({ workspace, signed, plist }) => {
        const product = 'packages/signer/Sources/Signer';
        const tasks = [
            { project: 'Signer', target: 'install' },
            { project: 'Signer', target: 'pack' },
            { project: 'Signer', target: 'build', configuration: 'release' },
            { project: 'Tool', target: 'pack' },
        ];
        const hashes = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
            return Promise.all(tasks.map((task) => workspace.hashed({ graph, ...task })));
        };
        workspace.write(signed);
        const before = await hashes();
        const changed = async (file: string, contents: string) => {
            const after = await workspace.withEdit(join(product, file), contents, hashes);
            return after.map((hash, index) => hash !== before[index]);
        };

        await expect(changed('main.swift', 'print("revised")\n')).resolves.toStrictEqual([true, true, true, false]);
        await expect(changed('Signer.entitlements', plist({ 'com.apple.application-identifier': 'TEAMID1234.example.signer' }))).resolves.toStrictEqual([true, true, false, false]);
        await expect(changed('Info.plist', plist({ CFBundleShortVersionString: '1.0.1' }))).resolves.toStrictEqual([false, true, false, false]);
    });

    it.for([
        {
            case: 'a source of a build file folder holding a project another plugin infers',
            addedFiles: { 'apps/Viewer/Sources/project.json': '{"name":"ViewerSources"}' },
            edited: { 'apps/Viewer/Sources/ViewerApp.swift': 'import SwiftUI\n' },
            changed: [{ project: 'Viewer', target: 'build', configuration: 'debug' }],
            unchanged: [],
        },
        { case: 'a Markdown file in an Xcode project folder', addedFiles: { 'apps/Viewer/README.md': '# Viewer\n' }, edited: { 'apps/Viewer/README.md': '# Viewer, edited\n' }, changed: [], unchanged: [{ project: 'Viewer', target: 'build', configuration: 'debug' }] },
        {
            case: 'the Info.plist an executable excludes from compilation',
            edited: { 'apps/Tool/Info.plist': '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.0.1</string></dict></plist>\n' },
            changed: [{ project: 'Tool', target: 'pack' }],
            unchanged: [{ project: 'Fixture-Package', target: 'build' }],
        },
        { case: 'a file of a folder an executable excludes', edited: { 'apps/Tool/server/main.ts': 'console.log("edited");\n' }, changed: [], unchanged: [{ project: 'Fixture-Package', target: 'build' }] },
        { case: 'a test target source', edited: { 'libs/tests/CoreTests/CoreTests.swift': 'import Core\nimport Testing\n\n@Test func oneIsStillOne() { #expect(one() == 1) }\n' }, changed: [{ project: 'Fixture-Package', target: 'test' }], unchanged: [{ project: 'Fixture-Package', target: 'build' }] },
        {
            case: 'a module no product links',
            edited: { 'libs/Loose/Loose.swift': 'public let loose = 1\n' },
            changed: [{ project: 'Fixture-Package', target: 'build' }],
            unchanged: [
                { project: 'Tool', target: 'pack' },
                { project: 'Viewer', target: 'build', configuration: 'debug' },
            ],
        },
        {
            case: 'a module each product links',
            edited: { 'libs/Core/Core.swift': 'public func one() -> Int { 2 }\n' },
            changed: [
                { project: 'Tool', target: 'pack' },
                { project: 'Viewer', target: 'build', configuration: 'debug' },
            ],
            unchanged: [],
        },
        {
            case: 'the default test plan of a workspace scheme',
            plans: ['Fixture'],
            addedFiles: { 'Fixture.xctestplan': '{ "testTargets": [{ "target": { "containerPath": "container:", "identifier": "CoreTests" } }] }' },
            edited: { 'Fixture.xctestplan': '{ "testTargets": [{ "target": { "containerPath": "container:", "identifier": "CoreTests" } }], "version": 1 }' },
            changed: [{ project: 'Fixture-Package', target: 'test' }],
            unchanged: [{ project: 'Fixture-Package', target: 'build' }],
        },
        {
            case: 'a test target of a standalone package',
            manifests: { 'standalone/Package.swift': 'let package = Package(name: "Standalone", targets: [.executableTarget(name: "cli"), .testTarget(name: "CliTests", dependencies: ["cli"])])\n' },
            addedFiles: { 'standalone/Sources/cli/main.swift': 'print("cli")\n', 'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n' },
            edited: { 'standalone/Tests/CliTests/CliTests.swift': 'import Testing\n@Test func ok() { #expect(1 == 1) }\n' },
            changed: [{ project: 'Standalone', target: 'test' }],
            unchanged: [{ project: 'Standalone', target: 'build' }],
        },
    ])('rehashes only the tasks reading $case on its edit', async ({ manifests = {}, plans = [], addedFiles, edited, changed, unchanged }, { workspace, xcode, swiftpm, scheme }) => {
        const hashes = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
            return Promise.all([...changed, ...unchanged].map((task) => workspace.hashed({ graph, ...task })));
        };
        workspace.write({ ...xcode, ...swiftpm(manifests), ...scheme('Fixture.xcworkspace', 'Fixture', { builds: ['Core', 'Middle', 'Loose', 'Tool'], tests: ['CoreTests'], plans, projects: ['apps/Viewer/Viewer.xcodeproj'] }), ...addedFiles });
        const before = await hashes();
        workspace.write(edited);
        const after = await hashes();

        expect(after.map((hash, index) => hash !== before[index])).toStrictEqual([...changed.map(() => true), ...unchanged.map(() => false)]);
    });

    it('rehashes the release pack of an application on an edit to the ExportOptions plist the plugin names, handing that plist to the pack', async ({ workspace, xcode, plist }) => {
        const exportOptions = '.config/xcode/ExportOptions.plist';
        const packed = async () => {
            const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist', exportOptions });
            const { exportOptions: handed } = await workspace.targetOptions(packExecutor.options, { graph, project: 'Viewer', target: 'pack', configuration: 'release' });
            return [await workspace.hashed({ graph, project: 'Viewer', target: 'pack', configuration: 'release' }), handed] as const;
        };
        workspace.write({ ...xcode, [exportOptions]: plist({ method: 'developer-id' }) });
        const [before] = await packed();
        workspace.write({ [exportOptions]: plist({ method: 'developer-id', signingStyle: 'manual' }) });
        const [after, handed] = await packed();

        expect({ rehashed: after !== before, handed }).toStrictEqual({ rehashed: true, handed: exportOptions });
    });
});

describe('inputs of packages', () => {
    it('selects presets by module and interfaces by target, following use declarations only for the attached producer', async ({ workspace, layouts }) => {
        workspace.write(layouts);
        const projects = ['Colors', 'Shapes', 'Manual'];
        const graph = await workspace.graph(swiftPlugin);
        const colors = ['libs/cpp/palette/palette.h', 'libs/cpp/palette/colors.json', 'libs/cpp/parameters/listing/outputs.jq'];
        const scripts = ['.config/cmake/digest.cmake', '.config/cmake/package.cmake'];
        const tracked = [...colors, 'libs/cpp/geometry/geometry.h', ...scripts];
        const inputs = async (revision: typeof graph) =>
            Promise.all(
                projects.map(async (project) => {
                    const { files } = await workspace.planned({ graph: revision, project, target: 'install' });
                    return tracked.filter((path) => files.includes(path));
                }),
            );

        await expect(inputs(graph)).resolves.toStrictEqual([colors, ['libs/cpp/geometry/geometry.h', ...scripts], []]);

        const revised = await workspace.write({ 'libs/cpp/shape/module.modulemap': 'module Shape { header "shape.h" use Palette export * }\n' }).graph(swiftPlugin, {}, graph);

        await expect(inputs(revised)).resolves.toStrictEqual([colors, ['libs/cpp/palette/palette.h', ...scripts], []]);
    });

    it('separates listing tools from CMake and its scanner and ignores shadowed programs', async ({ workspace, layouts, scratch, plist }) => {
        const decoy = scratch('directory-');
        const first = scratch('first-');
        const second = scratch('second-');
        mkdirSync(join(decoy, 'cmake'));
        workspace.write(layouts).commands({ cmake: 'exit 1' }, { folder: second }).commands({ driver: 'exit 3' }, { folder: first }).commands({}, { folder: decoy });
        const farm = join(workspace.root, '.cache/listing-tools/bin');
        mkdirSync(farm, { recursive: true });
        ['bash', 'jq', 'clang'].forEach((name) => writeFileSync(join(farm, name), 'exit 1', { mode: 0o755 }));
        const programs = scratch('programs-');
        writeFileSync(join(programs, 'clang'), 'exit 2', { mode: 0o755 });
        symlinkSync('driver', join(first, 'cmake'));
        vi.stubEnv('CMAKE_PREFIX_PATH', first);
        vi.stubEnv('CMAKE_PROGRAM_PATH', programs);
        const apps = scratch('applications-');
        vi.stubEnv('CMAKE_APPBUNDLE_PATH', apps);
        const projects = ['Shapes', 'Colors', 'Manual'];
        const products = async () => {
            const graph = await workspace.graph(swiftPlugin);
            return Promise.all(projects.map((project) => workspace.hashed({ graph, project, target: 'install' })));
        };
        const changed = async (previous: readonly string[]) => {
            const after = await products();
            return { after, projects: projects.filter((_, index) => previous[index] !== after[index]) };
        };
        const before = await products();
        writeFileSync(join(second, 'cmake'), 'exit 4');

        await expect(products()).resolves.toStrictEqual(before);

        writeFileSync(join(first, 'driver'), 'exit 5');
        const replaced = await changed(before);

        expect(replaced.projects).toStrictEqual(['Shapes']);

        mkdirSync(join(first, 'bin'));
        writeFileSync(join(first, 'bin/clang'), 'exit 6', { mode: 0o755 });
        const shadowed = await changed(replaced.after);

        expect(shadowed.projects).toStrictEqual(['Shapes']);

        writeFileSync(join(programs, 'clang'), 'exit 7');

        await expect(products()).resolves.toStrictEqual(shadowed.after);

        writeFileSync(join(farm, 'clang.cfg'), '-std=c2y\n');
        const configured = await changed(shadowed.after);

        expect(configured.projects).toStrictEqual(['Colors']);

        const bundle = join(apps, 'clang.app/Contents');
        mkdirSync(join(bundle, 'MacOS'), { recursive: true });
        writeFileSync(join(bundle, 'Info.plist'), plist({ CFBundleExecutable: 'scanner', CFBundleIdentifier: 'org.example.scanner', CFBundlePackageType: 'APPL' }));
        const executable = join(bundle, 'MacOS/scanner');
        writeFileSync(executable, 'exit 8', { mode: 0o755 });
        const bundled = await changed(configured.after);

        expect(bundled.projects).toStrictEqual(['Shapes']);

        writeFileSync(join(first, 'bin/clang'), 'exit 9');

        await expect(products()).resolves.toStrictEqual(bundled.after);

        writeFileSync(executable, 'exit 10');

        await expect(changed(bundled.after)).resolves.toMatchObject({ projects: ['Shapes'] });
    });

    it('rehashes a transitive header link when both destinations already supply identical input bytes', async ({ workspace, swiftpm }) => {
        workspace.write({
            ...swiftpm({
                'Package.swift': `let package = Package(name: "Bridge", targets: [
    .target(name: "A", dependencies: ["B"]),
    .target(name: "B", dependencies: ["C"]),
    .systemLibrary(name: "C")
])
`,
                'Other/Package.swift': 'let package = Package(name: "Independent", targets: [.target(name: "Lib")])\n',
            }),
            'Sources/A/A.swift': 'import B\n',
            'Sources/B/include/b.h': '#include "../../C/current.h"\n',
            'Sources/B/b.c': '#include "b.h"\n',
            'Sources/C/module.modulemap': 'module C { header "one.h" header "two.h" export * }\n',
            'Sources/C/one.h': 'int value(void);\n',
            'Sources/C/two.h': 'int value(void);\n',
            'Other/Sources/Lib/Lib.swift': 'public let other = 2\n',
        });
        const link = join(workspace.root, 'Sources/C/current.h');
        const hashes = async (destination: string) => {
            symlinkSync(destination, link);
            const graph = await workspace.graph(swiftPlugin);
            const bridge = { graph, project: 'Bridge', target: 'build' };
            const { files } = await workspace.planned(bridge);

            expect(files).toStrictEqual(expect.arrayContaining(['Sources/C/one.h', 'Sources/C/two.h']));

            const inputs = graph.nodes['Bridge']?.data.targets?.['build']?.inputs ?? [];

            expect(inputs).toContain('{workspaceRoot}/Sources/C/current.h');
            expect(inputs).toContain(`{workspaceRoot}/Sources/C/${destination}`);

            return { bridge: await workspace.hashed(bridge), other: await workspace.hashed({ graph, project: 'Independent', target: 'build' }) };
        };
        const first = await hashes('one.h');
        unlinkSync(link);
        const second = await hashes('two.h');

        expect(second.bridge).not.toBe(first.bridge);
        expect(second.other).toBe(first.other);
    });

    it('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', async ({ workspace, swiftpm }) => {
        const graph = await workspace
            .write({
                ...swiftpm({
                    'packages/kit/Package.swift': 'let package = Package(name: "KitPackage", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit")])\n',
                    'packages/consumer/Package.swift': 'let package = Package(name: "Consumer", dependencies: [.package(path: "../kit")], targets: [.executableTarget(name: "Consumer", dependencies: [.product(name: "Kit", package: "kit")])])\n',
                    'packages/other/Package.swift': 'let package = Package(name: "Other", targets: [.executableTarget(name: "Other")])\n',
                }),
                'packages/kit/Sources/Kit/Kit.swift': 'public let kit = "kit"\n',
                'packages/consumer/Sources/Consumer/main.swift': 'import Kit\nprint(kit)\n',
                'packages/other/Sources/Other/main.swift': 'print("other")\n',
            })
            .graph(swiftPlugin);
        const compiled = ['packages/consumer', 'packages/kit'].flatMap((folder) =>
            Schema.decodeSync(Described)(execFileSync(...workspace.spawned('swift', ['package', '--package-path', folder, 'describe', '--type', 'json'], { encoding: 'utf-8' }))).targets.flatMap(({ path, sources }) => sources.map((source) => join(folder, path, source))),
        );
        const hashed = hashedBy(graph.nodes['Consumer']?.data.targets?.['build']?.inputs);

        expect({ compiled: compiled.length, unhashed: compiled.filter((file) => !hashed(file)), foreign: hashed('packages/other/Sources/Other/main.swift') }).toStrictEqual({ compiled: 2, unhashed: [], foreign: false });
    });

    it('uses the applying package’s shader policy and Xcode settings and the plugin’s textures', async ({ workspace, swiftpm }) => {
        const client = (name: string) => `let package = Package(name: "${name}", dependencies: [.package(path: "../tools")], targets: [
    .target(name: "${name}", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin", package: "tools")])
])
`;
        const override = 'Halo/.config/metal.cfg';
        const fallback = 'tools/.config/metal.cfg';
        const settings = 'Halo/.config/xcode/xcode.xcconfig';
        const textures = 'tools/.config/metal-textures/textures.h';
        const shader = 'Halo/Sources/Halo/Metal/draw.metal';
        workspace.write({
            ...swiftpm({
                'tools/Package.swift': 'let package = Package(name: "Tools", products: [.plugin(name: "MetalShaderPlugin", targets: ["MetalShaderPlugin"])], targets: [.plugin(name: "MetalShaderPlugin", capability: .buildTool())])\n',
                'Halo/Package.swift': client('Halo'),
                'Glow/Package.swift': client('Glow'),
            }),
            'tools/Plugins/MetalShaderPlugin/Plugin.swift': 'import PackagePlugin\n',
            'Halo/Sources/Halo/Halo.swift': 'public let halo = 1\n',
            'Glow/Sources/Glow/Glow.swift': 'public let glow = 2\n',
            [shader]: '#include <metal_stdlib>\n',
            'Glow/Sources/Glow/Metal/draw.metal': '#include <metal_stdlib>\n',
            [override]: '-Os\n',
            [fallback]: '-O2\n',
            [settings]: 'MTL_ENABLE_DEBUG_INFO = INCLUDE_SOURCE\n',
            'tools/.config/xcode/xcode.xcconfig': 'MTL_ENABLE_DEBUG_INFO = NO\n',
            [textures]: '#pragma once\n',
        });
        const inputs = async () => {
            const graph = await workspace.graph(swiftPlugin);
            return Promise.all(
                ['Halo', 'Glow'].map(async (project) => {
                    const { files } = await workspace.planned({ graph, project, target: 'build' });
                    return [override, fallback, settings, 'tools/.config/xcode/xcode.xcconfig', textures, shader].filter((file) => files.includes(file));
                }),
            );
        };

        await expect(inputs()).resolves.toStrictEqual([
            [override, settings, textures, shader],
            [fallback, textures],
        ]);

        workspace.write({ [override]: null });

        await expect(inputs()).resolves.toStrictEqual([
            [fallback, settings, textures, shader],
            [fallback, textures],
        ]);
    });

    it('keeps unrelated shader settings out of literal plugin paths and follows a copied resource link', async ({ workspace, swiftpm }) => {
        workspace.write({
            ...swiftpm({
                'Package.swift': `let package = Package(name: "Kit", targets: [
    .target(name: "Style", resources: [.copy("Artwork/image.svg"), .copy("Artwork/title.txt")], plugins: ["Render"]),
    .plugin(name: "Render", capability: .buildTool())
])
`,
            }),
            'Sources/Style/Color.swift': 'public let color = 1\n',
            'Sources/Style/Artwork/title.txt': 'Style\n',
            '.config/metal.cfg': '-Os\n',
            '.config/xcode/xcode.xcconfig': 'MTL_ENABLE_DEBUG_INFO = INCLUDE_SOURCE\n',
            'Plugins/Render/Render.swift': `import PackagePlugin

@main struct Render: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let options = context.package.directoryURL.appending(path: "tools/options.json")
        let catalog = context.package.directoryURL.appending(path: "tools/catalog")
        return [.buildCommand(executable: try context.tool(named: "render").url, inputFiles: [options, catalog])]
    }
}
`,
            'tools/options.json': '{}\n',
            'tools/catalog/subfolder/entry.json': '{}\n',
            'tools/catalog-notes/entry.json': '{}\n',
            'images/one.svg': '<svg/>\n',
            'images/two.svg': '<svg/>\n',
        });
        const icon = join(workspace.root, 'Sources/Style/Artwork/image.svg');
        const read = async () => {
            const task = { graph: await workspace.graph(swiftPlugin), project: 'Kit', target: 'build' };
            const [hash, planned] = await Promise.all([workspace.hashed(task), workspace.planned(task)]);
            return { hash, files: planned.files };
        };
        symlinkSync('../../../images/one.svg', icon);
        const first = await read();

        expect(first.files.filter((file) => file.startsWith('tools/') || file.startsWith('images/') || file.startsWith('.config/')).toSorted()).toStrictEqual(['images/one.svg', 'tools/catalog/subfolder/entry.json', 'tools/options.json']);

        unlinkSync(icon);
        symlinkSync('../../../images/two.svg', icon);
        const second = await read();

        expect(second.hash).not.toBe(first.hash);
        expect(second.files).toContain('images/two.svg');
        expect(second.files).not.toContain('images/one.svg');

        workspace.write({ 'images/one.svg': '<svg width="10"/>\n' });

        await expect(read()).resolves.toMatchObject({ hash: second.hash });

        workspace.write({ 'images/two.svg': '<svg width="20"/>\n' });

        await expect(read()).resolves.not.toMatchObject({ hash: second.hash });
    });
});
