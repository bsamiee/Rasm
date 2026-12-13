import { uxpConfig } from '@rasm/uxp/vite.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(uxpConfig({ link: { config: new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url), server: 'atelier' } }));
