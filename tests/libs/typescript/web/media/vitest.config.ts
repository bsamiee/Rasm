import { vitestConfig } from '@rasm/testing/vitest';
import { ingest } from '@rasm/web-media/ingest/vite.node';
import { defaultClientConditions } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { browser: { engines: ['chromium'], plugins: [ingest], resolve: { conditions: defaultClientConditions.map((condition) => (condition === 'development|production' ? 'production' : condition)) } } });
