import { cloudflare } from '@cloudflare/vite-plugin';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { pdfjs } from '@rasm/media/vite';
import { checks } from '@rasm/vite/checks';
import { nodeBundle, worker } from '@rasm/web-hosting/bundle';
import { siteHead } from '@rasm/web-hosting/head';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'vite';
import hosting from '#/hosting.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    build: { target: 'esnext', minify: true, sourcemap: true, rolldownOptions: { output: { strictExecutionOrder: true, sourcemapExcludeSources: true } } },
    plugins: [
        checks(),
        react({ compiler: { panicThreshold: 'all_errors' } }),
        pdfjs(),
        nxReadySignal(),
        siteHead({ stylesheet: 'site/theme.css', fill: '--color-accent', background: '--color-background' }),
        nodeBundle('./server/main.ts'),
        cloudflare({ config: worker(hosting, { compatibilityDate: '2026-10-01', entrypoint: './server/main.ts', observability: { enabled: true, traces: { enabled: true } }, assets: { runWorkerFirst: ['/'] } }) }),
    ],
});
