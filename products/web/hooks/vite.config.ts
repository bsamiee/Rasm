import { fileURLToPath } from 'node:url';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { workspace } from '@rasm/vite/workspace';
import { hostedApp } from '@rasm/web-hosting/vite/hosted-app.node';
import { defineConfig } from 'vite';
import hosting from '#/hosting.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [buildDefaults(), workspace(), hostedApp(hosting, { server: fileURLToPath(import.meta.resolve('#/server/main')), worker: { compatibilityDate: '2026-11-27', workersDev: true } })] });
