import type { ProjectGraph } from '@nx/devkit';
import metal from '@rasm/nx-metal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it.extend('graphed', ({ workspace }) => {
    workspace.install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json')).write(PACKAGE);
    return (productsDir?: string): Promise<ProjectGraph> => workspace.graph(metal, { includes: ['libs/cpp'], headers: ['libs/cpp/graphics/shading/**/*.h'], checks: ['tests/**/*.metal', 'libs/swift/**/*.metal'], ...(productsDir !== undefined && { productsDir }) });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
