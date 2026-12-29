import { McpConfig } from '@rasm/mcp/config';
import { uxpVite } from '@rasm/uxp/vite.node';
import type { UserConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url);
const atelierPlugin = (): UserConfig => uxpVite({ link: McpConfig.serverUrl(config, 'atelier'), watch: [config] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { atelierPlugin };
