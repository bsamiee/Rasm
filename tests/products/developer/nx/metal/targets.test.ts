import { basename } from 'node:path';
import metal from '@rasm/nx-metal';
import { analyzeExecutor } from '@rasm/nx-metal/executors/analyze/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const SHADER = '#include <metal_stdlib>\n';
const TARGET = 'check--metal';

const PACKAGE = {
    'package.json': Formatter.formatJson({ name: 'workspace-root' }),
    '.config/metal.cfg': '-ffp-contract=off\n',
    'libs/cpp/graphics/shading/primitives.h': 'struct primitive { int x; };\n',
    'libs/cpp/layout.h': 'struct wrong_layout {};\n',
    'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
    'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
    'libs/swift/graphics/ShaderLayout/include/layout.h': 'struct layout { int x; };\n',
    'libs/swift/graphics/ShaderLayout/layout.c': '#include "layout.h"\n',
    'libs/swift/graphics/MetalShaderPlugin/MetalShaderPlugin.swift': 'import PackagePlugin\n@main struct MetalShaderPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
    'Plugins/Generate/Plugin.swift': 'import PackagePlugin\n',
    'Sources/Generated/Generated.swift': 'public let generated = 1\n',
    'libs/swift/graphics/Lines/Lines.swift': 'public let lines = "shaderInterfaceDigest"\n',
    'libs/swift/graphics/Lines/Metal/lines.h': 'struct lines { int x; };\n',
    'libs/swift/graphics/Vector/Vector.swift': 'public let vector = 1\n',
    'libs/swift/ui/Effects/Effects.swift': 'public let effects = 1\n',
    'libs/swift/ui/Effects/Metal/surface.h': 'struct surface { int x; };\n',
    'libs/swift/ui/Effects/Metal/README.md': '# Notes\n',
    ...Struct.Record(['libs/cpp/graphics/vector/winding.metal', 'tests/shader.metal', 'libs/swift/ui/Effects/Metal/demo.metal'], SHADER),
    'Package.swift': `// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "MetalSuite",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Effects", targets: ["Effects"]), .plugin(name: "MetalShaderPlugin", targets: ["MetalShaderPlugin"])],
    targets: [
        .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.headerSearchPath("../../../cpp/graphics/shading"), .unsafeFlags(["-I", "libs/cpp"])]),
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/graphics/MetalShaderPlugin"),
        .plugin(name: "Generate", capability: .buildTool()),
        .target(name: "Generated", plugins: ["Generate", "MetalShaderPlugin"]),
        .target(name: "Vector", dependencies: ["VectorLayout"], path: "libs/swift/graphics/Vector", swiftSettings: [.define("METAL_SHADER_LIBRARY")], plugins: [.plugin(name: "MetalShaderPlugin")]),
        .target(name: "Lines", dependencies: ["ShaderLayout", "Vector"], path: "libs/swift/graphics/Lines", exclude: ["Metal"], cSettings: [.define("METAL_SHADER_LIBRARY")], swiftSettings: [.unsafeFlags(["-Xcc", "-DMETAL_SHADER_LIBRARY"]), .define("METAL_SHADER_LIBRARY", .when(configuration: .debug))]),
        .target(name: "Effects", dependencies: ["ShaderLayout", "Lines", "VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["Metal"], swiftSettings: [.define("METAL_SHADER_LIBRARY")], plugins: [.plugin(name: "MetalShaderPlugin")]),
    ]
)
`,
};

const prepare = (workspace: Workspace) => workspace.install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json')).write(PACKAGE);
const swift = (workspace: Workspace) => workspace.graph(metal, { includes: ['libs/cpp'], headerRoots: ['libs/cpp/graphics/shading'], checks: ['tests/**/*.metal', 'libs/swift/**/*.metal'] });

const it = Workspace.it
    .extend('graph', { scope: 'file' }, ({ fileWorkspace }) => swift(prepare(fileWorkspace)))
    .extend('hashes', { scope: 'file' }, async ({ fileWorkspace, graph }) => {
        const hashed = (current = graph) => fileWorkspace.hashed({ graph: current, project: 'Effects', target: TARGET });
        return { before: await hashed(), rehash: async () => hashed(await swift(fileWorkspace)) };
    });

// --- [TESTS] ---------------------------------------------------------------------------

it('omits attachments with only generated shaders and assigns unowned shaders to the workspace', ({ graph }) => {
    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ Effects: 'libs/swift/ui/Effects', Vector: 'libs/swift/graphics/Vector', 'workspace-root': '.' });
});

it('assigns linked shaders and their include paths to one analysis group, with loose shaders grouped at the workspace root', async ({ fileWorkspace, graph }) => {
    const targets = await Promise.all(['Effects', 'Vector', 'workspace-root'].map((project) => fileWorkspace.targetOptions(analyzeExecutor.options, { graph, project, target: TARGET })));

    expect(targets.map(({ groups }) => groups.map(Struct.pick(['units', 'includes'])))).toStrictEqual([
        [{ units: ['libs/swift/ui/Effects/Metal/demo.metal'], includes: ['libs/swift/ui/Effects/Metal', 'libs/swift/graphics/ShaderLayout/include', 'libs/cpp/graphics/vector', 'libs/swift/graphics/Lines/Metal', 'libs/cpp/graphics/shading', 'libs/cpp'] }],
        [{ units: ['libs/cpp/graphics/vector/winding.metal'], includes: ['libs/cpp/graphics/vector', 'libs/cpp'] }],
        [{ units: ['tests/shader.metal'], includes: ['libs/cpp'] }],
    ]);
});

it('keeps unsupported manifest warnings without warning about generated-only attachments', async ({ workspace }) => {
    const warnings = vi.spyOn(console, 'warn').mockReturnValue(undefined);
    await swift(prepare(workspace).write({ 'Next/Package.swift': '// swift-tools-version: 999.0\nimport PackageDescription\nlet package = Package(name: "Next")\n' }));

    expect(warnings.mock.calls).toStrictEqual([[expect.stringMatching(/Next\/Package\.swift.*999\.0/v)]]);
});

it('follows literal file sets and the recursive glob across child manifests without compiling text includes', async ({ workspace }) => {
    const root = 'libs/cpp/graphics/vector';
    prepare(workspace).write({
        [`${root}/vector.c`]: '#include "vector.h"\n',
        [`${root}/Public Headers/vector.h`]: '',
        [`${root}/exported/point.h`]: '',
        ...Struct.Record(
            ['child', 'passes', 'sibling'].map((folder) => `${root}/${folder}/CMakeLists.txt`),
            '',
        ),
        [`${root}/passes/nested/pass.metal`]: '#include "../../sibling/text.metal"\n',
        [`${root}/sibling/text.metal`]: '#include "constants"\n',
        [`${root}/sibling/constants`]: '#define PRECISION 16\n',
        ...Struct.Record([`${root}/child/listed.metal`, `${root}/child/unlisted.metal`], SHADER),
    });
    const plan = async (pattern: string) => {
        const graph = await swift(
            workspace.write({
                [`${root}/CMakeLists.txt`]: `add_library(vector STATIC vector.c)
target_sources(vector
    PRIVATE FILE_SET kernels TYPE HEADERS BASE_DIRS child FILES child/listed.metal
    PUBLIC FILE_SET HEADERS BASE_DIRS "Public Headers" FILES "Public Headers/vector.h"
    INTERFACE FILE_SET shared TYPE HEADERS BASE_DIRS exported FILES exported/point.h)
install(FILES child/unlisted.metal DESTINATION share)
file(GLOB_RECURSE passes CONFIGURE_DEPENDS "${pattern}")
`,
            }),
        );
        const task = { graph, project: 'Vector', target: TARGET };
        const { groups } = await workspace.targetOptions(analyzeExecutor.options, task);
        const { files } = await workspace.planned(task);

        expect(files).toContain(`${root}/sibling/constants`);
        expect(groups.map(Struct.get('includes'))).toStrictEqual([[`${root}/Public Headers`, `${root}/exported`, 'libs/cpp']]);

        return groups.flatMap(Struct.get('units')).map((file) => file.slice(root.length + 1));
    };

    await expect(plan('passes/*.metal')).resolves.toStrictEqual(['child/listed.metal', 'passes/nested/pass.metal', 'winding.metal']);
    await expect(plan('*.metal')).resolves.toStrictEqual(['child/listed.metal', 'child/unlisted.metal', 'passes/nested/pass.metal', 'sibling/text.metal', 'winding.metal']);
});

it('tracks the first matching extensionless include beside a declared shader outside Metal', async ({ workspace }) => {
    const folder = 'libs/swift/ui/Effects/Stages';
    const fallback = 'libs/cpp/levels';
    const local = `${folder}/levels`;
    prepare(workspace).write({ [`${folder}/draw.metal`]: '#include <levels>\n', [fallback]: '#define LEVELS 3\n', 'libs/swift/ui/Effects/Metal/quality.cfg': '-Os\n', 'libs/swift/ui/Effects/Metal/passes/other.cfg': '-ffast-math\n' });
    const inputs = async () => {
        const task = { graph: await swift(workspace), project: 'Effects', target: TARGET };
        const { groups } = await workspace.targetOptions(analyzeExecutor.options, task);

        expect(groups).toMatchObject([{ units: ['libs/swift/ui/Effects/Metal/demo.metal', 'libs/swift/ui/Effects/Stages/draw.metal'], options: ['@libs/swift/ui/Effects/Metal/passes/other.cfg', '@libs/swift/ui/Effects/Metal/quality.cfg'] }]);
        expect(groups[0]?.includes?.slice(0, 2)).toStrictEqual(['libs/swift/ui/Effects/Metal', folder]);

        const { files } = await workspace.planned(task);
        return [local, fallback].filter((file) => files.includes(file));
    };

    await expect(inputs()).resolves.toStrictEqual([fallback]);

    workspace.write({ [local]: '#define LEVELS 4\n' });

    await expect(inputs()).resolves.toStrictEqual([local]);
});

it('analyzes the shaders of each package under the metal.cfg that package holds, and under the one beside the plugin where it holds none', async ({ workspace }) => {
    const client = (configuration: string) => `clients/${configuration}`;

    const sources = (name: string) => ({
        [`${client(name)}/Package.swift`]: `// swift-tools-version: 6.4
import PackageDescription

let package = Package(name: "${name}", platforms: [.macOS(.v27)], dependencies: [.package(path: "../..")], targets: [
    .target(name: "${name}", dependencies: [.product(name: "Effects", package: "${basename(workspace.root)}")], path: ".", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin", package: "${basename(workspace.root)}")]),
])
`,
        [`${client(name)}/${name}.swift`]: 'public let halo = 1\n',
        [`${client(name)}/Metal/halo.metal`]: SHADER,
    });
    const override = 'clients/Halo/.config/metal.cfg';
    prepare(workspace).write({ ...sources('Halo'), ...sources('Glow'), [override]: '-ffp-contract=on\n' });
    const graph = await swift(workspace);
    const projects = ['Halo', 'Glow', 'Effects'];
    const options = await Promise.all(projects.map((project) => workspace.targetOptions(analyzeExecutor.options, { graph, project, target: TARGET })));

    expect(options.map(({ config, groups }) => ({ config, units: groups.flatMap(Struct.get('units')) }))).toStrictEqual([
        { config: 'clients/Halo/.config/metal.cfg', units: ['clients/Halo/Metal/halo.metal'] },
        { config: '.config/metal.cfg', units: ['clients/Glow/Metal/halo.metal'] },
        { config: '.config/metal.cfg', units: ['libs/swift/ui/Effects/Metal/demo.metal'] },
    ]);

    const hashes = (current: typeof graph) => Promise.all(projects.map((project) => workspace.hashed({ graph: current, project, target: TARGET })));
    const before = await hashes(graph);
    const edited = await hashes(await swift(workspace.write({ '.config/metal.cfg': '-ffp-contract=fast\n' })));

    expect(edited.map((hash, index) => hash !== before[index])).toStrictEqual([false, true, true]);

    const inherited = await swift(workspace.write({ [override]: null }));
    const halo = { graph: inherited, project: 'Halo', target: TARGET };

    await expect(workspace.targetOptions(analyzeExecutor.options, halo)).resolves.toMatchObject({ config: '.config/metal.cfg' });
    await expect(workspace.hashed(halo)).resolves.not.toBe(edited[0]);
});

it('updates shader compiler options when a Swift package reads a new module declaration', async ({ workspace }) => {
    prepare(workspace).write({
        'Package.swift': `// swift-tools-version: 6.4
import Foundation
import PackageDescription

let folder = "libs/swift/graphics/ShaderLayout"
let map = URL(filePath: Context.packageDirectory).appending(path: folder + "/include/module.modulemap")
let declaration = try String(contentsOf: map, encoding: .utf8)
let name = String(declaration.split(separator: " ")[1])
let package = Package(name: "MetalSuite", targets: [
    .target(name: name, path: folder, cSettings: [.define(name)]),
    .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/graphics/MetalShaderPlugin"),
    .target(name: "Effects", dependencies: [.target(name: name)], path: "libs/swift/ui/Effects", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),
])
`,
    });

    const options = async (name: string) => {
        workspace.write({ 'libs/swift/graphics/ShaderLayout/include/module.modulemap': `module ${name} { header "layout.h" export * }\n` });
        const { groups } = await workspace.targetOptions(analyzeExecutor.options, { graph: await swift(workspace), project: 'Effects', target: TARGET });
        return groups.map(Struct.pick(['units', 'options']));
    };

    await expect(options('Point')).resolves.toStrictEqual([{ units: ['libs/swift/ui/Effects/Metal/demo.metal'], options: ['-DPoint'] }]);
    await expect(options('Vector')).resolves.toStrictEqual([{ units: ['libs/swift/ui/Effects/Metal/demo.metal'], options: ['-DVector'] }]);
});

it.for<{ readonly file: keyof typeof PACKAGE; readonly rehashed: boolean }>([
    { file: 'libs/swift/ui/Effects/Metal/demo.metal', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/surface.h', rehashed: true },
    { file: 'libs/swift/graphics/ShaderLayout/include/layout.h', rehashed: true },
    { file: 'libs/cpp/graphics/vector/winding.metal', rehashed: true },
    { file: 'libs/cpp/graphics/shading/primitives.h', rehashed: true },
    { file: '.config/metal.cfg', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/README.md', rehashed: false },
])('check of a target rehashes when $file changes: $rehashed', { concurrent: false }, async ({ file, rehashed }, { fileWorkspace, hashes }) => {
    const after = await fileWorkspace.withEdit(file, '// edited\n', hashes.rehash);

    expect(after !== hashes.before).toBe(rehashed);
});

it('selects native shaders for the configured Ninja database and rehashes when their CMake inputs change', async ({ workspace }) => {
    prepare(workspace).write({ 'libs/cpp/materials/CMakeLists.txt': 'target_metallib(mat SOURCES sub/a.metal OPTIONS ${extra_flags})\n', 'libs/cpp/materials/sub/a.metal': SHADER });
    const run = () => workspace.graph(metal, { includes: ['libs/cpp'], checks: ['**/*.metal'], cmakePreset: 'xcode' });
    const graph = await run();
    const task = { project: 'workspace-root', target: TARGET };
    const { groups, cmake } = await workspace.targetOptions(analyzeExecutor.options, { graph, ...task });
    const before = await workspace.hashed({ graph, ...task });

    expect(graph.nodes[task.project]?.data.targets?.[task.target]?.dependsOn).toContainEqual({ target: 'configure', configuration: 'xcode' });
    expect(cmake).toStrictEqual({ tree: '.', preset: 'xcode', units: ['libs/cpp/graphics/vector/winding.metal', 'libs/cpp/materials/sub/a.metal', 'tests/shader.metal'] });
    expect(groups).toStrictEqual([{ units: ['libs/cpp/materials/sub/a.metal', 'tests/shader.metal'], includes: ['libs/cpp'], pkgConfig: [], options: [] }]);

    workspace.write({ 'libs/cpp/materials/CMakeLists.txt': 'target_metallib(mat SOURCES sub/a.metal OPTIONS -mllvm -inline-threshold=500000)\n' });
    const after = await workspace.hashed({ graph: await run(), ...task });

    expect(after).not.toBe(before);
});
