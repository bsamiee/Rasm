import { claudeCodePlugin } from '@rasm/claude-harness/vite';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(claudeCodePlugin(import.meta.dirname));
