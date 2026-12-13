import { createTestUtils } from '@morev/stylelint-testing-library';
import taraz from 'stylelint-taraz';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const harness = createTestUtils({
    testFunctions: { describe, it, expect },
    plugins: [...taraz.plugins],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { harness };
