import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { packages: 'tests/{libs,products,tools,e2e}/**/package.json', sequential: 'tests/products/developer/nx/*/package.json' });
