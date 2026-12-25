import { fileURLToPath } from 'node:url';
import { exactRegex } from '@rolldown/pluginutils';
import { Codegen } from 'effect';
import { normalizePath, type Plugin } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (specifier: string) => normalizePath(fileURLToPath(import.meta.resolve(specifier)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const ingestVite: Plugin = {
    name: '@rasm/web-media/ingest/vite.node',
    enforce: 'pre',
    applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
    resolveId: { filter: { id: exactRegex('node:fs/promises') }, handler: (_id, importer) => (importer?.split('?', 1)[0] === locate('@6over3/zeroperl-ts') ? locate('#/ingest/interpreter-file') : undefined) },
    config: () => ({
        worker: { format: 'es', plugins: () => [ingestVite] },
        optimizeDeps: {
            exclude: ['@6over3/zeroperl-ts', '@uswriting/exiftool'],
            rolldownOptions: { plugins: [{ name: '@rasm/web-media/ingest/vite.node:scan', transform: { filter: { id: exactRegex(locate('#/ingest/worker')) }, handler: (code) => `${code}\nimport ${Codegen.literal('#/ingest/runner.worker')};` } }] },
        },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ingestVite };
