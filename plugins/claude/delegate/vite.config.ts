import { claudeCodePlugin } from '@rasm/claude-harness/vite';
import { checks } from '@rasm/vite/checks';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), claudeCodePlugin()] });
