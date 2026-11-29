import { claudeCodePlugin } from '@rasm/vite/claude-code-plugin';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(claudeCodePlugin(import.meta.dirname));
