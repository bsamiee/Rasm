import { cloudflare } from '@cloudflare/vite-plugin';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { pdfjs } from '@rasm/media/vite';
import { checks } from '@rasm/vite/checks';
import { cloudflareConfig } from '@rasm/web-hosting/vite/cloudflare';
import { head } from '@rasm/web-hosting/vite/head';
import { nodeBundle } from '@rasm/web-hosting/vite/node';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'vite';
import hosting from '#/hosting.config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRY = './server/main.ts';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    build: { target: 'esnext', minify: true, sourcemap: true, rolldownOptions: { output: { strictExecutionOrder: true, sourcemapExcludeSources: true } } },
    plugins: [
        checks(),
        react({ compiler: { panicThreshold: 'all_errors' } }),
        pdfjs(),
        nxReadySignal(),
        head({ stylesheet: 'site/theme.css', fill: '--color-accent', background: '--color-background' }),
        nodeBundle(ENTRY),
        cloudflare({ config: cloudflareConfig(hosting, { compatibilityDate: '2026-10-01', entrypoint: ENTRY, observability: { enabled: true, traces: { enabled: true } }, assets: { runWorkerFirst: ['/'] } }) }),
    ],
});
