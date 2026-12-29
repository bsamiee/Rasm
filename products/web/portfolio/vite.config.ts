import { fileURLToPath } from 'node:url';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { hostedApp } from '@rasm/web-hosting/vite/hosted-app.node';
import { siteIcons } from '@rasm/web-hosting/vite/site-icons.node';
import { ingestVite } from '@rasm/web-media/ingest/vite.node';
import { pdfVite } from '@rasm/web-media/view/pdf/vite.node';
import { uiVite } from '@rasm/web-ui/vite.node';
import { Result } from 'effect';
import { defineConfig, type PluginOption } from 'vite';
import hosting from '#/hosting.config';
import { Labels } from '#/model/labels';
import theme from '#/theme.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { colors } = Result.getOrThrow(theme.scheme());

const devTools: PluginOption = DevToolsVite.plugin({ dispatch: true, fields: ['id'], overlay: { exclude: ['ReceivedUploadEvent'], webMcp: { dispatch: true } }, workbench: { cases: '/site/**/*.cases.ts', setup: ['virtual:@rasm/web-ui/theme.css', '/site/page.css'] } });

export default defineConfig({
    devtools: { apply: 'serve' },
    build: { target: 'esnext', sourcemap: true, chunkImportMap: true },
    environments: {
        client: {
            build: {
                rolldownOptions: {
                    output: {
                        codeSplitting: {
                            groups: [
                                { name: 'pdfjs', test: /[\/\\]node_modules[\/\\]pdfjs-dist[\/\\]legacy[\/\\]build[\/\\]/v },
                                { name: 'effect', tags: ['$initial'], test: /[\/\\]node_modules[\/\\]effect[\/\\]dist[\/\\](?!ui[\/\\])/v },
                                { name: 'packages', tags: ['$initial'], test: /[\/\\]node_modules[\/\\]/v },
                            ],
                        },
                    },
                },
            },
        },
    },
    plugins: [
        buildDefaults(),
        workspace(),
        uiVite(theme),
        devTools,
        pdfVite,
        ingestVite,
        nxTask({ readySignal: true }),
        siteIcons({ fill: colors['accent-text'], background: colors.canvas, icon: 'icons/mark.svg', manifest: { name: Labels.siteName } }),
        hostedApp(hosting, { server: fileURLToPath(import.meta.resolve('#/server/main')), worker: { compatibilityDate: '2026-11-27' } }),
    ],
});
