import { McpConfig } from '@rasm/mcp/config';
import { uxpVite } from '@rasm/uxp/vite.node';
import type { Plugin } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url);
const atelierVite = (): Plugin[] => uxpVite({ link: McpConfig.serverUrl(config, 'atelier'), watch: [config] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { atelierVite };
