import { objectModelVite } from '@rasm/object-model/vite.node';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { emitFiles } from '@rasm/vite/emit-files';
import { macros } from '@rasm/vite/macros';
import { singleExecutable } from '@rasm/vite/single-executable';
import { workspace } from '@rasm/vite/workspace';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: [
        buildDefaults(),
        workspace(),
        macros(),
        emitFiles({ files: { root: new URL('.', import.meta.resolve('@swc/wasm')), include: ['*.wasm'] }, consumer: 'server' }),
        objectModelVite({ '@types/photoshop': ['**/*.d.ts'], '@adobe/premierepro': ['**/*.d.ts'], '@adobe/cc-ext-uxp-types': ['**/*.d.ts'], 'indesign-uxp-types': ['*.d.ts', 'flat/**/*.d.ts'], 'types-for-adobe': ['shared/*.d.ts'] }),
        singleExecutable({ entry: 'main.ts', name: 'Atelier Server', node: { env: 'NODE_SEA_EXECUTABLE' } }),
    ],
});
