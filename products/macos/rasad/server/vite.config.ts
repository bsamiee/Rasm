import { buildDefaults } from '@rasm/vite/build-defaults';
import { singleExecutable } from '@rasm/vite/single-executable';
import { workspace } from '@rasm/vite/workspace';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [buildDefaults(), workspace(), singleExecutable({ entry: 'main.ts', name: 'Rasad Server', node: { env: 'NODE_SEA_EXECUTABLE' } })] });
