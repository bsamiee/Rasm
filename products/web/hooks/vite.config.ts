import { cloudflare } from '@cloudflare/vite-plugin';
import { checks } from '@rasm/vite/checks';
import { App } from '@rasm/web-hosting/app';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(({ mode }) => ({ build: { target: 'esnext', sourcemap: true }, plugins: [checks(), mode === App.bundle.environment ? [] : cloudflare({ types: { generate: false } }), nodeServer('./server/main.ts')] }));
