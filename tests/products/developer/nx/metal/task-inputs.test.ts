import { expect } from 'vitest';
import { test } from '#/shader-package';

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { file: 'libs/swift/ui/Effects/Metal/demo.metal', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/surface.h', rehashed: true },
    { file: 'libs/swift/graphics/ShaderLayout/include/layout.h', rehashed: true },
    { file: 'libs/cpp/graphics/vector/winding.metal', rehashed: true },
    { file: 'libs/cpp/graphics/shading/primitives.h', rehashed: true },
    { file: '.config/metal.cfg', rehashed: true },
    { file: 'libs/swift/ui/Effects/Metal/README.md', rehashed: false },
])('check--metal of a target rehashes when $file changes: $rehashed', async ({ file, rehashed }, { workspace, graphed }) => {
    const hashed = async () => workspace.hashed({ graph: await graphed(), project: 'Effects', target: 'check--metal' });
    const before = await hashed();

    workspace.write({ [file]: '// edited\n' });

    const after = await hashed();

    expect(after !== before).toBe(rehashed);
});
