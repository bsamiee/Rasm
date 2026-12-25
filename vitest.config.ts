import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { packages: 'tests/{libs,products,tools,support,e2e}/**/package.json' });
