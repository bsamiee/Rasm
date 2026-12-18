import { analyze } from '@rasm/nx-metal/executors/analyze/executor';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/shader-package';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('check--metal', () => {
    test('analyzes the Metal folder of a target and the shaders of the native modules it links, searching each header folder those modules export', async ({ workspace, graphed }) => {
        const graph = await graphed();

        const [effects, root] = await Promise.all(['Effects', 'workspace-root'].map((project) => workspace.targetOptions(analyze.options, { graph, project, target: 'check--metal' })));

        expect(effects?.groups.flatMap(({ units }) => units).toSorted()).toStrictEqual(['libs/cpp/graphics/vector/winding.metal', 'libs/swift/ui/Effects/Metal/demo.metal']);
        expect(effects?.groups.flatMap(({ includes }) => includes).toSorted()).toStrictEqual(['libs/cpp/graphics/shading', 'libs/cpp/graphics/vector', 'libs/swift/graphics/ShaderLayout/include', 'libs/swift/ui/Effects/Metal']);
        expect(root?.groups.flatMap(({ units }) => units)).toStrictEqual(['tests/shader.metal']);
    });
});

describe('bench--metal', () => {
    test.for([
        { productsDir: '.cache/swiftpm/Release', measured: ['workspace-root'] },
        { productsDir: undefined, measured: [] },
    ])('measures the compiled libraries of the project owning .config where productsDir is $productsDir', async ({ productsDir, measured }, { graphed }) => {
        const { nodes } = await graphed(productsDir);

        expect(Record.keys(Record.filter(nodes, ({ data }) => data.targets?.['bench--metal'] !== undefined))).toStrictEqual(measured);
    });
});
