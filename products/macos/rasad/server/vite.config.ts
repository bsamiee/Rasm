import process from 'node:process';
import { checks } from '@rasm/vite/checks';
import { nxTask } from '@rasm/vite/nx-task';
import { singleExecutable } from '@rasm/vite/single-executable';
import { workspace } from '@rasm/vite/workspace';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), workspace(), nxTask({ inputs: [{ env: 'NODE_SEA_EXECUTABLE' }] }), singleExecutable({ entry: 'main.ts', name: 'Rasad Server', node: process.env['NODE_SEA_EXECUTABLE'] })] });
