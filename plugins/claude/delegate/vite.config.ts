import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [modVite()] });
