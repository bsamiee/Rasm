import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.workspace(import.meta.dirname, { test: 'tests/{libs,products,tools,e2e}/**/package.json' });
