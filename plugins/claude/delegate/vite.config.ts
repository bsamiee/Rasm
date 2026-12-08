import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { checks } from '@rasm/vite/checks';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), claudeCodePlugin()] });
