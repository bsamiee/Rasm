import { vitestConfig } from '@rasm/testing/vitest/config';
import { ingestVite } from '@rasm/web-media/ingest/vite.node';
import { pdfVite } from '@rasm/web-media/view/pdf/vite.node';
import { uiVite } from '@rasm/web-ui/vite.node';
import { defaultClientConditions } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { plugins: [ingestVite, pdfVite, uiVite()], resolve: { conditions: defaultClientConditions.map((condition) => (condition === 'development|production' ? 'production' : condition)) } } } });
