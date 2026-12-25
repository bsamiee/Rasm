import { vitestConfig } from '@rasm/testing/vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { optimizeDeps: { exclude: ['css-tree'] } } } });
