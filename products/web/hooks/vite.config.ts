import { checks } from '@rasm/vite/checks';
import { workspace } from '@rasm/vite/workspace';
import { hostedApp } from '@rasm/web-hosting/vite/hosted-app.node';
import { defineConfig } from 'vite';
import hosting from '#/hosting.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ build: { target: 'esnext', sourcemap: true }, plugins: [checks(), workspace(), hostedApp(hosting, { server: './server/main.ts', worker: { compatibilityDate: '2026-11-27', observability: { enabled: true, traces: { enabled: true } }, workersDev: true } })] });
