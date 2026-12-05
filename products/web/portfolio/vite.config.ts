import { cloudflare } from '@cloudflare/vite-plugin';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { pdfjs } from '@rasm/media/vite';
import { checks } from '@rasm/vite/checks';
import { nodeServer } from '@rasm/web-hosting/vite/node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRY = './server/main.ts';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    build: { target: 'esnext', minify: true, sourcemap: true, rolldownOptions: { output: { strictExecutionOrder: true, sourcemapExcludeSources: true } } },
    plugins: [checks(), react({ compiler: { panicThreshold: 'all_errors' } }), pdfjs(), nxReadySignal(), siteAssets({ stylesheet: 'site/theme.css', fill: '--color-accent', background: '--color-background' }), nodeServer(ENTRY), cloudflare({ types: { generate: false } })],
});
