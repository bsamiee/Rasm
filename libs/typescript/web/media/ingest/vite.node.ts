import { fileURLToPath } from 'node:url';
import { emitFiles } from '@rasm/vite/emit-files';
import { exactRegex } from '@rolldown/pluginutils';
import { Codegen } from 'effect';
import { normalizePath, type PluginOption } from 'vite';
import { MetadataEngine } from '#/ingest/file-metadata';

// --- [COMPOSITION] ---------------------------------------------------------------------

const ingest: PluginOption = [
    emitFiles({ files: { root: new URL('.', import.meta.resolve(`@6over3/zeroperl-ts/${MetadataEngine.wasm.file}`)), include: [MetadataEngine.wasm.file], dest: MetadataEngine.wasm.folder } }),
    {
        name: '@rasm/web-media/ingest/vite.node',
        enforce: 'pre',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        resolveId: { filter: { id: /^node:/v }, handler: (id, importer) => (importer === fileURLToPath(import.meta.resolve('@6over3/zeroperl-ts')) ? { id, external: true } : undefined) },
        config: () => ({
            optimizeDeps: { rolldownOptions: { plugins: [{ name: '@rasm/web-media/ingest/vite.node:scan', transform: { filter: { id: exactRegex(normalizePath(fileURLToPath(import.meta.resolve('#/ingest/worker')))) }, handler: (code) => `${code}\nimport ${Codegen.literal('#/ingest/runner.worker')};` } }] } },
        }),
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { ingest };
