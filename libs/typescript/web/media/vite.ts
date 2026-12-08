import { fileURLToPath } from 'node:url';
import { emitFiles } from '@rasm/vite/emit-files';
import type { PluginOption } from 'vite';
import { Metadata } from '#/metadata';

// --- [COMPOSITION] ---------------------------------------------------------------------

const exiftool: PluginOption = [
    emitFiles.plugin({ root: new URL('.', import.meta.resolve(`@6over3/zeroperl-ts/${Metadata.wasm.file}`)), include: [Metadata.wasm.file], dest: Metadata.wasm.folder }),
    {
        name: '@rasm/web-media/vite',
        enforce: 'pre',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        resolveId: { filter: { id: /^node:/u }, handler: (id, importer) => (importer === fileURLToPath(import.meta.resolve('@6over3/zeroperl-ts')) ? { id, external: true } : undefined) },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { exiftool };
