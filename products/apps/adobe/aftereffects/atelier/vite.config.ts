import { ServerConfig } from '@rasm/mcp/server-config';
import { uxpVite } from '@rasm/uxp/vite.node';
import { defineConfig } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const SERVERS = new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(uxpVite({ link: ServerConfig.serverUrl(SERVERS, 'atelier'), watch: [SERVERS] }));
