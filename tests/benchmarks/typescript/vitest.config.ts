import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.workspace(import.meta.dirname, { benchmark: '**/package.json' });
