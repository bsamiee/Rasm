import { ServerConfig } from '@rasm/mcp/server-config';
import { uxpVite } from '@rasm/uxp/vite.node';
import { defineConfig } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const MCP_CONFIG = new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(uxpVite({ link: ServerConfig.serverUrl(MCP_CONFIG, 'atelier'), watch: [MCP_CONFIG] }));
