import { Record } from 'effect';
import { expect } from 'vitest';
import { test } from '#/shader-package';

// --- [TESTS] ---------------------------------------------------------------------------

test('infers a project for each Swift target that uses MetalShaderPlugin, and gives the shaders no target owns to the project owning .config', async ({ graphed }) => {
    const { nodes } = await graphed();

    expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual({ Effects: 'libs/swift/ui/Effects', 'workspace-root': '.' });
});
