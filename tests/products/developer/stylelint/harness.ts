import { createTestUtils } from '@morev/stylelint-testing-library';
import plugins from '@rasm/stylelint';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const harness = createTestUtils({
    testFunctions: { describe, it, expect },
    plugins: [...plugins],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { harness };
