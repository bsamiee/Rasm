import { vitestConfig } from '@rasm/testing/vitest';
import { ingestVite } from '@rasm/web-media/ingest/vite.node';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { defaultClientConditions } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { browser: { plugins: [ingestVite, ThemePlugin(Theme.default)], resolve: { conditions: defaultClientConditions.map((condition) => (condition === 'development|production' ? 'production' : condition)) } } });
