import { readServerUrl } from '@rasm/mcp/harness';
import { uxpConfig } from '@rasm/uxp/vite';
import { Effect } from 'effect';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(Effect.map(readServerUrl(new URL('../../../../../plugins/shared/adobe/.mcp.json', import.meta.url), 'atelier'), (link) => uxpConfig({ link }))));
