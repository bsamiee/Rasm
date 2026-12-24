import { analyze } from '@rasm/nx-metal/executors/analyze/executor';
import { expect } from 'vitest';
import { test } from '#/shader-package';

// --- [TESTS] ---------------------------------------------------------------------------

test('assigns linked shaders and their include paths to one analysis group, with loose shaders grouped at the workspace root', async ({ workspace, graphed }) => {
    const graph = await graphed();
    const targets = await Promise.all(['Effects', 'workspace-root'].map((project) => workspace.targetOptions(analyze.options, { graph, project, target: 'check--metal' })));

    expect(targets.map(({ groups }) => groups.map(({ units, includes }) => ({ units, includes: includes?.toSorted() })))).toStrictEqual([
        [{ units: ['libs/cpp/graphics/vector/winding.metal', 'libs/swift/ui/Effects/Metal/demo.metal'], includes: ['libs/cpp', 'libs/cpp/graphics/shading', 'libs/cpp/graphics/vector', 'libs/swift/graphics/ShaderLayout/include', 'libs/swift/ui/Effects/Metal'] }],
        [{ units: ['tests/shader.metal'], includes: ['libs/cpp'] }],
    ]);
});
