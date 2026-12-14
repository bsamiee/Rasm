import { spawnSync } from 'node:child_process';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import metalPlugin from '@rasm/nx-metal';
import { analyze } from '@rasm/nx-metal/executors/analyze/executor';
import { bench } from '@rasm/nx-metal/executors/bench/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Predicate, Record } from 'effect';
import { filterUsingGlobPatterns } from 'nx/src/hasher/task-hasher';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = [import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json')] as const;
const METAL_CONFIG = fileURLToPath(new URL('../../../../../.config/metal.cfg', import.meta.url));
const METAL_RUNNER = fileURLToPath(new URL('metal.ts', import.meta.resolve('@rasm/nx-metal')));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-metal static analysis and AIR recursion checks', () => {
    it('re-checks a Metal translation unit when an included shader changes and excludes markdown edits', ({ workspace }) => {
        const library = 'shaders/varying.metal';
        const unit = 'shaders/main.metal';
        const args = [METAL_RUNNER, `--config=${METAL_CONFIG}`, '--header=shaders/**/*', '--', unit, library];
        const baseline = spawnSync(
            ...workspace
                .write({
                    [library]: '#include <metal_stdlib>\ninline auto shade_value() -> float { return 1.0F; }\n',
                    [unit]: '#include <metal_stdlib>\n#include "varying.metal"\n[[kernel]] void write_value(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = shade_value(); }\n',
                })
                .spawned(execPath, args, { encoding: 'utf-8' }),
        );
        const incremental = spawnSync(...workspace.write({ [library]: '#include <metal_stdlib>\ninline auto shade_value() -> metal::float2 { return metal::float2(1.0F); }\n' }).spawned(execPath, args, { encoding: 'utf-8', env: { NX_METAL_INPUTS: Formatter.formatJson([library]) } }));

        expect([baseline.status, incremental.status]).toStrictEqual([0, 1]);
        expect(incremental.stderr).toContain(`${unit}:3:`);
    });

    it('infers per-module and standalone check--metal targets with markdown exclusions and optional bench--metal', async ({ workspace }) => {
        workspace.install(...INSTALLED).write({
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
            'Package.swift': `// swift-tools-version: 6.4\nimport PackageDescription\n\nlet package = Package(
    name: "MetalSuite",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Effects", targets: ["Effects"])],
    targets: [
        .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.headerSearchPath("../../../cpp/graphics/shading")]),
        .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"),
        .plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/developer/MetalShaderPlugin"),
        .target(name: "Effects", dependencies: ["ShaderLayout", "VectorLayout"], path: "libs/swift/ui/Effects", exclude: ["Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),
    ]
)\n`,
        });

        const graph = await workspace.graph(metalPlugin, {
            includes: ['libs/cpp'],
            headers: ['libs/cpp/graphics/shading/**/*.h'],
            checks: ['tests/**/*.metal', 'libs/swift/**/*.metal'],
            productsDir: '.cache/swiftpm/Release',
            baselinesPath: 'tests/benchmarks/baselines',
            ledgerPath: 'tests/benchmarks/ledger/decision.tsv',
        });

        const [effectsOptions, rootOptions, benchOptions] = await Promise.all([
            Workspace.targetOptions(analyze.options, { graph, project: 'Effects', target: 'check--metal' }),
            Workspace.targetOptions(analyze.options, { graph, project: 'workspace-root', target: 'check--metal' }),
            Workspace.targetOptions(bench.options, { graph, project: 'workspace-root', target: 'bench--metal' }),
        ]);

        const candidateFiles = ['libs/swift/ui/Effects/Metal/demo.metal', 'libs/swift/ui/Effects/Metal/surface.h', 'libs/swift/ui/Effects/Metal/README.md', 'libs/swift/graphics/ShaderLayout/include/layout.h', 'libs/cpp/graphics/vector/winding.metal', 'libs/cpp/graphics/shading/primitives.h'].map((file) => ({
            file,
            hash: file,
        }));

        const matchedEffectsInputs = filterUsingGlobPatterns(
            'libs/swift/ui/Effects',
            candidateFiles,
            (graph.nodes['Effects']?.data.targets?.['check--metal']?.inputs ?? []).flatMap((input) => (Predicate.isString(input) ? [input.replace(/^(?<negation>!?)\{workspaceRoot\}\//u, '$<negation>')] : [])),
        ).map(({ file }) => file);

        expect({
            nodes: Record.keys(graph.nodes).toSorted(),
            effectsUnits: effectsOptions.groups.flatMap(({ units }) => units),
            effectsIncludes: effectsOptions.groups.flatMap(({ includes }) => includes),
            rootUnits: rootOptions.groups.flatMap(({ units }) => units),
            matchedEffectsInputs,
            benchOptions: { productsDir: benchOptions.productsDir, baselinesDir: benchOptions.baselinesDir, ledgerPath: benchOptions.ledgerPath },
        }).toStrictEqual({
            nodes: ['Effects', 'workspace-root'],
            effectsUnits: ['libs/cpp/graphics/vector/winding.metal', 'libs/swift/ui/Effects/Metal/demo.metal'],
            effectsIncludes: ['libs/swift/ui/Effects/Metal', 'libs/swift/graphics/ShaderLayout/include', 'libs/cpp/graphics/vector', 'libs/cpp/graphics/shading'],
            rootUnits: ['tests/shader.metal'],
            matchedEffectsInputs: ['libs/swift/ui/Effects/Metal/demo.metal', 'libs/swift/ui/Effects/Metal/surface.h', 'libs/swift/graphics/ShaderLayout/include/layout.h', 'libs/cpp/graphics/vector/winding.metal', 'libs/cpp/graphics/shading/primitives.h'],
            benchOptions: { productsDir: '.cache/swiftpm/Release', baselinesDir: 'tests/benchmarks/baselines', ledgerPath: 'tests/benchmarks/ledger/decision.tsv' },
        });
    });

    it('executes @rasm/nx-metal:analyze directly over valid shaders', async ({ workspace }) => {
        const graph = await workspace
            .install(...INSTALLED)
            .write({
                'package.json': Formatter.formatJson({ name: 'shader-pkg' }),
                '.config/metal.cfg': '-ffp-contract=off\n-Werror\n',
                'shaders/add.metal': '#include <metal_stdlib>\n[[kernel]] void add(device float* out [[buffer(0)]], uint id [[thread_position_in_grid]]) { out[id] = 1.0F; }\n',
            })
            .graph(metalPlugin, { manifests: [], checks: ['shaders/**/*.metal'] });

        const result = await workspace.execute(analyze, { graph, project: 'shader-pkg', target: 'check--metal' });

        expect(result.success).toBe(true);
    });
});
