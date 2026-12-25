import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { parts: { node: { test: { globalSetup: 'global-setup.ts', include: ['*.test.ts', '{host,plugin,session}/**/*.test.ts'] } } } });
