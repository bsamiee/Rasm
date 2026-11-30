import { readServerUrl } from '@rasm/mcp/harness';
import { uxpBuild } from '@rasm/uxp/vite';
import { Effect } from 'effect';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(Effect.map(readServerUrl(new URL('../../../../../plugins/shared/creative-cloud/.mcp.json', import.meta.url), 'atelier'), (link) => uxpBuild({ link }))));
