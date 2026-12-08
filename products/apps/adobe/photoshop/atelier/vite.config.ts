import { McpConfig } from '@rasm/mcp/client/config';
import { uxpConfig } from '@rasm/uxp/vite';
import { Effect } from 'effect';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(McpConfig.serverUrl(new URL(import.meta.resolve('../../../../../plugins/shared/adobe/.mcp.json')), 'atelier').pipe(Effect.map((link) => uxpConfig({ link })))));
