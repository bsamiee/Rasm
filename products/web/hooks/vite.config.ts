import { cloudflare } from '@cloudflare/vite-plugin';
import { checks } from '@rasm/vite/checks';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ build: { target: 'esnext', sourcemap: true }, plugins: [checks(), cloudflare({ types: { generate: false } }), nodeServer('./server/main.ts')] });
