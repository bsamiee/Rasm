import { vitestConfig } from '@rasm/testing/vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { node: { test: { exclude: ['sample-plugin/tests/**'] } } } });
