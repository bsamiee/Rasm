import { cloudflare } from '@cloudflare/vite-plugin';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { readySignal } from '@rasm/nx-vite/ready-signal';
import { pdfjs } from '@rasm/pdf/viewer/vite';
import { checks } from '@rasm/vite/checks';
import { assetHeaders } from '@rasm/web-hosting/vite/asset-headers';
import { nodeServer } from '@rasm/web-hosting/vite/node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets';
import { ingest } from '@rasm/web-media/ingest/vite';
import { defineConfig, type PluginOption } from 'vite';
import hosting from '#/hosting.config';
import { Labels } from '#/media/labels';
import theme from '#/theme.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({
    dispatch: true,
    overlay: { webMcp: { dispatch: true } },
    workbench: { cases: '/site/**/*.cases.ts', setup: ['virtual:@rasm/web-ui/theme.css', '/site/theme.css'] },
});

export default defineConfig({
    build: { target: 'esnext', sourcemap: true },
    plugins: [checks(), theme.plugin(), devTools, pdfjs, ingest, readySignal(), siteAssets({ scheme: theme.color, fill: 'accent', background: 'canvas', icon: 'icons/mark.svg', manifest: { name: Labels.siteName } }), cloudflare({ types: { generate: false } }), assetHeaders(hosting), nodeServer('./server/main.ts')],
});
