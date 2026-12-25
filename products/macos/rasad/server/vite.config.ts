import { checks } from '@rasm/vite/checks';
import { singleExecutable } from '@rasm/vite/single-executable';
import { workspace } from '@rasm/vite/workspace';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), workspace(), singleExecutable({ entry: 'main.ts', name: 'Rasad Server', node: { env: 'NODE_SEA_EXECUTABLE' } })] });
