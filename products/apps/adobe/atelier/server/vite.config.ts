import { typeScriptDeclarations } from '@rasm/object-model/vite.node';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { macros } from '@rasm/vite/macros';
import { singleExecutable } from '@rasm/vite/single-executable';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: [
        checks(),
        macros(),
        emitFiles.plugin({ root: new URL('.', import.meta.resolve('@swc/wasm')), include: ['*.wasm'], consumer: 'server' }),
        typeScriptDeclarations({ '@types/photoshop': ['**/*.d.ts'], '@adobe/premierepro': ['**/*.d.ts'], '@adobe/cc-ext-uxp-types': ['**/*.d.ts'], 'indesign-uxp-types': ['*.d.ts', 'flat/**/*.d.ts'], 'types-for-adobe': ['shared/*.d.ts'] }),
        singleExecutable('main.ts', 'Atelier Server'),
    ],
});
