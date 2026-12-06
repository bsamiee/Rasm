import { join } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { singleExecutable } from '@rasm/vite/single-executable';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), singleExecutable(join(import.meta.dirname, 'main.ts'), 'server')] });
