import { ServerConfig } from '@rasm/mcp/client/server-config.node';
import { uxpConfig } from '@rasm/uxp/vite.node';
import { Effect } from 'effect';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(ServerConfig.serverUrl(new URL(import.meta.resolve('../../../../../plugins/shared/adobe/.mcp.json')), 'atelier').pipe(Effect.map((link) => uxpConfig({ link })))));
