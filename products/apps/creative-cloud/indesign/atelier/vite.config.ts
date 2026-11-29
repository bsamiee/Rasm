import { readDeclarations } from '@rasm/indesign/scripting/declarations.node';
import { readServerUrl } from '@rasm/mcp/harness';
import { Declaration } from '@rasm/object-model/declaration';
import { uxpBuild } from '@rasm/uxp/vite';
import { Effect, Schema } from 'effect';
import { defineConfig, mergeConfig, type Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECLARED = /^indesign-uxp-types\/flat\?inline$/u;
const MOUNTED = '\0declared';
const INLINED = Declaration.Model.pipe(Schema.fromJsonString, Schema.fromJsonString);

// --- [COMPOSITION] ---------------------------------------------------------------------

const declared: Plugin = {
    name: 'declared',
    enforce: 'pre',
    resolveId: { filter: { id: DECLARED }, handler: () => MOUNTED },
    load: {
        filter: { id: new RegExp(`^${RegExp.escape(MOUNTED)}$`, 'u') },
        handler: () => Effect.runPromise(Effect.map(Effect.flatMap(readDeclarations(), Schema.encodeEffect(INLINED)), (text) => `export default ${text}`)),
    },
};

export default defineConfig(() => Effect.runPromise(Effect.map(readServerUrl(new URL('../../../../../plugins/shared/creative-cloud/.mcp.json', import.meta.url), 'atelier'), (link) => mergeConfig(uxpBuild({ link }), { plugins: [declared] }))));
