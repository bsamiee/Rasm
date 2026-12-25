import { join } from 'node:path';
import { extensionVite } from '@rasm/web-extension/vite.node';
import { build } from 'vite';
import type { TestProject } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly unpackedExtension: string;
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = async (project: TestProject) => {
    const outDir = join(project.tmpDir, 'unpacked');
    await build({ configFile: false, root: join(import.meta.dirname, 'sample-extension'), logLevel: 'silent', build: { outDir, emptyOutDir: true }, plugins: [extensionVite()] });
    project.provide('unpackedExtension', outDir);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
