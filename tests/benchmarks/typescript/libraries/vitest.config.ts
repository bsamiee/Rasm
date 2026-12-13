import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.benchmark(import.meta.dirname, ['**/*.bench.ts']);
