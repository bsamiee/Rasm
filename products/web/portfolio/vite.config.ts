import { cloudflare } from '@cloudflare/vite-plugin';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { pdfjs } from '@rasm/pdf/pdfjs/vite';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { readySignal } from '@rasm/vite/ready-signal';
import { nodeServer } from '@rasm/web-hosting/vite/node';
import { siteAssets } from '@rasm/web-hosting/vite/site-assets';
import { defineConfig, type PluginOption } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({
    dispatch: true,
    overlay: { webMcp: { dispatch: true } },
    workbench: { cases: '/site/**/*.cases.ts', setup: '/site/theme.css' },
});

export default defineConfig({
    build: { target: 'esnext', sourcemap: true },
    plugins: [
        checks(),
        devTools,
        pdfjs,
        emitFiles.plugin({ root: new URL('.', import.meta.resolve('@6over3/zeroperl-ts/zeroperl.wasm')), include: ['zeroperl.wasm'], dest: 'exiftool/dist/esm' }),
        readySignal(),
        siteAssets({ stylesheet: 'site/theme.css', fill: '--color-accent', background: '--color-canvas', icon: 'icons/mark.svg' }),
        cloudflare({ types: { generate: false } }),
        nodeServer('./server/main.ts'),
    ],
});
