import { fileURLToPath } from 'node:url';
import { emitFiles } from '@rasm/vite/emit-files';
import type { PluginOption } from 'vite';
import { MetadataEngine } from '#/ingest/metadata';

// --- [COMPOSITION] ---------------------------------------------------------------------

const exiftool: PluginOption = [
    emitFiles.plugin({ root: new URL('.', import.meta.resolve(`@6over3/zeroperl-ts/${MetadataEngine.wasm.file}`)), include: [MetadataEngine.wasm.file], dest: MetadataEngine.wasm.folder }),
    {
        name: '@rasm/web-media/vite',
        enforce: 'pre',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        resolveId: { filter: { id: /^node:/u }, handler: (id, importer) => (importer === fileURLToPath(import.meta.resolve('@6over3/zeroperl-ts')) ? { id, external: true } : undefined) },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { exiftool };
