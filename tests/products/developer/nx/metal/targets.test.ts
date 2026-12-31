import { basename } from 'node:path';
import metal from '@rasm/nx-metal';
import { analyzeExecutor } from '@rasm/nx-metal/executors/analyze/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const SHADER = '#include <metal_stdlib>\n';
const TARGET = 'check--metal';

const PACKAGE = {
    'package.json': Formatter.formatJson({ name: 'workspace-root' }),
    '.config/metal.cfg': '-ffp-contract=off\n',
    'libs/cpp/graphics/shading/primitives.h': 'struct primitive { int x; };\n',
    'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
    'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
    'libs/swift/graphics/ShaderLayout/include/layout.h': 'struct layout { int x; };\n',
    'libs/swift/graphics/ShaderLayout/layout.c': '#include "layout.h"\n',
    'libs/swift/graphics/MetalShaderPlugin/MetalShaderPlugin.swift': 'import PackagePlugin\n@main struct MetalShaderPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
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
    products: [.library(name: "Effects", targets: ["Effects"])],
    targets: [
        .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.headerSearchPath("../../../cpp/graphics/shading")]),
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/graphics/MetalShaderPlugin"),
        .target(name: "Vector", dependencies: ["VectorLayout"], path: "libs/swift/graphics/Vector", swiftSettings: [.define("METAL_SHADER_LIBRARY")], plugins: [.plugin(name: "MetalShaderPlugin")]),
        .target(name: "Lines", dependencies: ["ShaderLayout", "Vector"], path: "libs/swift/graphics/Lines", exclude: ["Metal"], cSettings: [.define("METAL_SHADER_LIBRARY")]),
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

it('infers a project for each Swift target that uses MetalShaderPlugin, and gives the shaders no target owns to the project owning .config', ({ graph }) => {
    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ Effects: 'libs/swift/ui/Effects', Vector: 'libs/swift/graphics/Vector', 'workspace-root': '.' });
});

it('assigns linked shaders and their include paths to one analysis group, with loose shaders grouped at the workspace root', async ({ fileWorkspace, graph }) => {
    const targets = await Promise.all(['Effects', 'Vector', 'workspace-root'].map((project) => fileWorkspace.targetOptions(analyzeExecutor.options, { graph, project, target: TARGET })));

    expect(targets.map(({ groups }) => groups.map(Struct.pick(['units', 'includes'])))).toStrictEqual([
        [{ units: ['libs/swift/ui/Effects/Metal/demo.metal'], includes: ['libs/swift/ui/Effects/Metal', 'libs/swift/graphics/ShaderLayout/include', 'libs/swift/graphics/Lines/Metal', 'libs/cpp/graphics/shading', 'libs/cpp'] }],
        [{ units: ['libs/cpp/graphics/vector/winding.metal'], includes: ['libs/cpp'] }],
        [{ units: ['tests/shader.metal'], includes: ['libs/cpp'] }],
    ]);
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

    prepare(workspace).write({ ...sources('Halo'), ...sources('Glow'), [`${client('Halo')}/.config/metal.cfg`]: '-ffp-contract=on\n' });
    const graph = await swift(workspace);
    const options = await Promise.all(['Halo', 'Glow', 'Effects'].map((project) => workspace.targetOptions(analyzeExecutor.options, { graph, project, target: TARGET })));

    expect(options.map(({ config, groups }) => ({ config, units: groups.flatMap(Struct.get('units')) }))).toStrictEqual([
        { config: 'clients/Halo/.config/metal.cfg', units: ['clients/Halo/Metal/halo.metal'] },
        { config: '.config/metal.cfg', units: ['clients/Glow/Metal/halo.metal'] },
        { config: '.config/metal.cfg', units: ['libs/swift/ui/Effects/Metal/demo.metal'] },
    ]);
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
        return groups.flatMap(Struct.get('options'));
    };

    await expect(options('Point')).resolves.toStrictEqual(['-DPoint']);
    await expect(options('Vector')).resolves.toStrictEqual(['-DVector']);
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
