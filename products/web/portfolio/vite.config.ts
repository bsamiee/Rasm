import { cloudflare } from '@cloudflare/vite-plugin';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { readySignal } from '@rasm/nx-vite/ready-signal';
import { pdfjs } from '@rasm/pdf/pdfjs/vite';
import { checks } from '@rasm/vite/checks';
import { nodeServer } from '@rasm/web-hosting/vite/node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets';
import { exiftool } from '@rasm/web-media/vite';
import { defineConfig, type PluginOption } from 'vite';
import theme from '#/theme.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({
    dispatch: true,
    overlay: { webMcp: { dispatch: true } },
    workbench: { cases: '/site/**/*.cases.ts', setup: ['virtual:@rasm/web-ui/theme.css', '/site/theme.css'] },
});

export default defineConfig({
    build: { target: 'esnext', sourcemap: true },
    plugins: [checks(), theme.plugin(), devTools, pdfjs, exiftool, readySignal(), siteAssets({ scheme: theme.color, fill: 'accent', background: 'canvas', icon: 'icons/mark.svg' }), cloudflare({ types: { generate: false } }), nodeServer('./server/main.ts')],
});
