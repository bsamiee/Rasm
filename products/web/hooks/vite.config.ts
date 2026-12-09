import { checks } from '@rasm/vite/checks';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), nodeServer('./server/main.ts')] });
