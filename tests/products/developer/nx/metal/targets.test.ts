import type { ProjectGraph } from '@nx/devkit';
import metal from '@rasm/nx-metal';
import { analyzeExecutor } from '@rasm/nx-metal/executors/analyze/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const PACKAGE = {
    'package.json': Formatter.formatJson({ name: 'workspace-root' }),
    '.config/metal.cfg': '-ffp-contract=off\n',
    'libs/cpp/graphics/shading/primitives.h': 'struct primitive { int x; };\n',
    'libs/cpp/graphics/vector/module.modulemap': 'module VectorLayout {\n    header "vector.h"\n    export *\n}\n',
    'libs/cpp/graphics/vector/vector.h': 'struct segment { int x; };\n',
    'libs/cpp/graphics/vector/winding.metal': '#include <metal_stdlib>\n',
    'tests/shader.metal': '#include <metal_stdlib>\n',
    'libs/swift/graphics/ShaderLayout/include/layout.h': 'struct layout { int x; };\n',
    'libs/swift/graphics/ShaderLayout/layout.c': '#include "layout.h"\n',
    'libs/swift/developer/MetalShaderPlugin/plugin.swift': 'import PackagePlugin\n@main struct MetalShaderPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
    'libs/swift/ui/Effects/Effects.swift': 'public let effects = 1\n',
    'libs/swift/ui/Effects/Metal/demo.metal': '#include <metal_stdlib>\n',
    'libs/swift/ui/Effects/Metal/surface.h': 'struct surface { int x; };\n',
    'libs/swift/ui/Effects/Metal/README.md': '# Notes\n',
    'Package.swift': `// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "MetalSuite",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Effects", targets: ["Effects"])],
    targets: [
        .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.headerSearchPath("../../../cpp/graphics/shading")]),
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/developer/MetalShaderPlugin"),
        .target(name: "Effects", dependencies: ["ShaderLayout", "VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),
    ]
)
`,
};

const test = Workspace.it.extend('graphed', ({ workspace }) => {
    workspace.install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json')).write(PACKAGE);
    return (): Promise<ProjectGraph> => workspace.graph(metal, { includes: ['libs/cpp'], headers: ['libs/cpp/graphics/shading/**/*.h'], checks: ['tests/**/*.metal', 'libs/swift/**/*.metal'] });
});

// --- [TESTS] ---------------------------------------------------------------------------

test('infers a project for each Swift target that uses MetalShaderPlugin, and gives the shaders no target owns to the project owning .config', async ({ graphed }) => {
    const { nodes } = await graphed();

    expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual({ Effects: 'libs/swift/ui/Effects', 'workspace-root': '.' });
});

test('assigns linked shaders and their include paths to one analysis group, with loose shaders grouped at the workspace root', async ({ workspace, graphed }) => {
    const graph = await graphed();
    const targets = await Promise.all(['Effects', 'workspace-root'].map((project) => workspace.targetOptions(analyzeExecutor.options, { graph, project, target: 'check--metal' })));

    expect(targets.map(({ groups }) => groups.map(({ units, includes }) => ({ units, includes: includes?.toSorted() })))).toStrictEqual([
        [{ units: ['libs/cpp/graphics/vector/winding.metal', 'libs/swift/ui/Effects/Metal/demo.metal'], includes: ['libs/cpp', 'libs/cpp/graphics/shading', 'libs/cpp/graphics/vector', 'libs/swift/graphics/ShaderLayout/include', 'libs/swift/ui/Effects/Metal'] }],
        [{ units: ['tests/shader.metal'], includes: ['libs/cpp'] }],
    ]);
});

test.for([
    { file: 'libs/swift/ui/Effects/Metal/demo.metal', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/surface.h', rehashed: true },
    { file: 'libs/swift/graphics/ShaderLayout/include/layout.h', rehashed: true },
    { file: 'libs/cpp/graphics/vector/winding.metal', rehashed: true },
    { file: 'libs/cpp/graphics/shading/primitives.h', rehashed: true },
    { file: '.config/metal.cfg', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/README.md', rehashed: false },
])('check of a target rehashes when $file changes: $rehashed', async ({ file, rehashed }, { workspace, graphed }) => {
    const hashed = async () => workspace.hashed({ graph: await graphed(), project: 'Effects', target: 'check--metal' });
    const before = await hashed();

    workspace.write({ [file]: '// edited\n' });

    const after = await hashed();

    expect(after !== before).toBe(rehashed);
});

test('derives literal target_metallib OPTIONS from CMakeLists.txt, skips variable expansions, and rehashes when that CMakeLists.txt changes', async ({ workspace }) => {
    workspace
        .install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'))
        .write({ ...PACKAGE, 'libs/cpp/materials/CMakeLists.txt': 'target_metallib(mat SOURCES sub/a.metal OPTIONS -mllvm -inline-threshold=1000000 ${extra_flags})\n', 'libs/cpp/materials/sub/a.metal': '#include <metal_stdlib>\n' });
    const run = async () => workspace.graph(metal, { includes: ['libs/cpp'], headers: ['libs/cpp/graphics/shading/**/*.h'], checks: ['tests/**/*.metal', 'libs/cpp/materials/**/*.metal', 'libs/swift/**/*.metal'] });
    const graph = await run();
    const { groups } = await workspace.targetOptions(analyzeExecutor.options, { graph, project: 'workspace-root', target: 'check--metal' });
    const before = await workspace.hashed({ graph, project: 'workspace-root', target: 'check--metal' });

    expect(groups.map(({ units, options }) => ({ units, options }))).toStrictEqual([
        { units: ['libs/cpp/materials/sub/a.metal'], options: ['-mllvm', '-inline-threshold=1000000'] },
        { units: ['tests/shader.metal'], options: undefined },
    ]);

    workspace.write({ 'libs/cpp/materials/CMakeLists.txt': 'target_metallib(mat SOURCES sub/a.metal OPTIONS -mllvm -inline-threshold=500000)\n' });
    const after = await workspace.hashed({ graph: await run(), project: 'workspace-root', target: 'check--metal' });

    expect(after).not.toBe(before);
});
