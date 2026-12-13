import { createTestUtils } from '@morev/stylelint-testing-library';
import rasm from '@rasm/stylelint';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const harness = createTestUtils({
    testFunctions: { describe, it, expect },
    plugins: [...rasm.plugins],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { harness };
