import process from 'node:process';
import { typeScriptDeclarations } from '@rasm/object-model/vite.node';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { macros } from '@rasm/vite/macros';
import { nxTask } from '@rasm/vite/nx-task';
import { singleExecutable } from '@rasm/vite/single-executable';
import { workspace } from '@rasm/vite/workspace';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: [
        checks(),
        workspace(),
        macros(),
        emitFiles({ files: { root: new URL('.', import.meta.resolve('@swc/wasm')), include: ['*.wasm'] }, consumer: 'server' }),
        typeScriptDeclarations({ '@types/photoshop': ['**/*.d.ts'], '@adobe/premierepro': ['**/*.d.ts'], '@adobe/cc-ext-uxp-types': ['**/*.d.ts'], 'indesign-uxp-types': ['*.d.ts', 'flat/**/*.d.ts'], 'types-for-adobe': ['shared/*.d.ts'] }),
        nxTask({ inputs: [{ env: 'NODE_SEA_EXECUTABLE' }] }),
        singleExecutable({ entry: 'main.ts', name: 'Atelier Server', node: process.env['NODE_SEA_EXECUTABLE'] }),
    ],
});
