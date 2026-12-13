import { vitestConfig } from '@rasm/testing/vitest';
import { ingest } from '@rasm/web-media/ingest/vite.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withBrowser(import.meta.dirname, { plugins: [ingest] });
