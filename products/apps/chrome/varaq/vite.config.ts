import { extensionVite } from '@rasm/web-extension/vite.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [extensionVite()] });
