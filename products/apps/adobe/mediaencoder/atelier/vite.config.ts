import { McpConfig } from '@rasm/mcp/config';
import { uxpConfig } from '@rasm/uxp/vite';
import { Effect } from 'effect';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(Effect.map(McpConfig.serverUrl(new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url), 'atelier'), (link) => uxpConfig({ link }))));
