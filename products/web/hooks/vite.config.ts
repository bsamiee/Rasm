import { cloudflare } from '@cloudflare/vite-plugin';
import { checks } from '@rasm/vite/checks';
import { workspace } from '@rasm/vite/workspace';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ build: { target: 'esnext', sourcemap: true }, plugins: [checks(), workspace(), cloudflare({ types: { generate: false } }), nodeServer('./server/main.ts')] });
