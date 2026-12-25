import { fileURLToPath } from 'node:url';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { checks } from '@rasm/vite/checks';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { defineConfig, type Plugin, type PluginOption } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({ dispatch: true, port: 4775, workbench: { cases: '/../../../libs/typescript/web/**/*.cases.ts', setup: [fileURLToPath(import.meta.resolve('#/root-attributes')), 'virtual:@rasm/web-ui/theme.css', '@rasm/web-ui/styles/index.css'] } });

const home: Plugin = {
    name: 'workbench-home',
    configureServer: ({ middlewares }) => {
        middlewares.use(({ url = '/' }, response, next) => {
            const answer = /^\/(?:\?|$)/v.test(url)
                ? () => {
                      response.writeHead(302, { location: url.replace('/', '/__workbench/') }).end();
                  }
                : next;
            answer();
        });
    },
};

export default defineConfig({ plugins: [checks(), workspace(), home, ThemePlugin(Theme.default), devTools, nxTask({ readySignal: true })], optimizeDeps: { include: ['@effect/ui-devtools', 'effect/ui/html', 'effect/ui/testing'] }, server: { port: 5174 } });
