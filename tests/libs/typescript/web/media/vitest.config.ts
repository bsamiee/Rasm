import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withBrowser(import.meta.dirname, { optimizeDeps: { include: ['effect/ui/html/testing', 'effect/ui/testing'] } });
