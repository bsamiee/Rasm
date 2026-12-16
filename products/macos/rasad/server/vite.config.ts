import { checks } from '@rasm/vite/checks';
import { singleExecutable } from '@rasm/vite/single-executable';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), singleExecutable('main.ts', 'Rasad Server')] });
