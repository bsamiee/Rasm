import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.partition(import.meta.dirname, () => ({ unit: { test: { include: ['destination.test.ts', 'key.test.ts', 'protocol/mux.test.ts'] } }, integration: { test: { ...vitestConfig.long, globalSetup: ['./global-setup.ts'] } } }));
