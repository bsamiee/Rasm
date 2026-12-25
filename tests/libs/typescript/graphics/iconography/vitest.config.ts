import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { browser: { optimizeDeps: { exclude: ['css-tree'] } } });
