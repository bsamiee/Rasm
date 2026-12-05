import { cloudflare } from '@cloudflare/vite-plugin';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { pdfjs } from '@rasm/media/vite';
import { checks } from '@rasm/vite/checks';
import { nodeServer } from '@rasm/web-hosting/vite/node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    build: { target: 'esnext', sourcemap: true, rolldownOptions: { output: { sourcemapExcludeSources: true } } },
    plugins: [checks(), react({ compiler: { panicThreshold: 'all_errors' } }), pdfjs(), nxReadySignal(), siteAssets({ stylesheet: 'site/theme.css', fill: '--color-accent', background: '--color-background', icon: 'icons/mark.svg' }), cloudflare({ types: { generate: false } }), nodeServer('./server/main.ts')],
});
