import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(claudeCodePlugin());
