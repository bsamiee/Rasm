import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { parts: { unit: { test: { include: ['destination.test.ts', 'key.test.ts', 'protocol/mux.test.ts'] } }, integration: { test: { globalSetup: ['./global-setup.ts'] } } } });
