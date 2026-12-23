import { cloudflare } from '@cloudflare/vite-plugin';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { pdfViewerAssets } from '@rasm/pdf/viewer/vite.node';
import { checks } from '@rasm/vite/checks';
import { readySignal } from '@rasm/vite/ready-signal';
import { App } from '@rasm/web-hosting/app';
import { assetHeaders } from '@rasm/web-hosting/vite/asset-headers.node';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets.node';
import { ingest } from '@rasm/web-media/ingest/vite.node';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { defineConfig, type PluginOption } from 'vite';
import hosting from '#/hosting.config';
import { Labels } from '#/model/labels';
import theme from '#/theme.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({ dispatch: true, overlay: { webMcp: { dispatch: true } }, workbench: { cases: '/site/**/*.cases.ts', setup: ['virtual:@rasm/web-ui/theme.css', '/site/theme.css'] } });

export default defineConfig(({ mode }) => ({
    devtools: { apply: 'serve' },
    build: { target: 'esnext', sourcemap: true },
    environments: { client: { build: { rolldownOptions: { output: { codeSplitting: { groups: [{ name: 'effect-ui', test: /[\/\\]node_modules[\/\\]effect[\/\\]dist[\/\\]ui[\/\\]/v, minShareCount: 2 }] } } } } } },
    plugins: [
        checks(),
        ThemePlugin(theme),
        devTools,
        pdfViewerAssets,
        ingest,
        readySignal(),
        siteAssets({ scheme: theme.color, fill: 'accent', background: 'canvas', icon: 'icons/mark.svg', manifest: { name: Labels.siteName } }),
        mode === App.bundle.environment ? [] : [cloudflare({ types: { generate: false } }), assetHeaders(hosting)],
        nodeServer('./server/main.ts'),
    ],
}));
