import { fileURLToPath } from 'node:url';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { Theme } from '@rasm/web-ui/theme';
import { uiVite } from '@rasm/web-ui/vite.node';
import { defineConfig, type Plugin, type PluginOption } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const CASES = '../../../libs/typescript/web/**/*.cases.ts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({ dispatch: true, port: 4775, workbench: { cases: `/${CASES}`, setup: [fileURLToPath(import.meta.resolve('#/root-attributes.browser')), 'virtual:@rasm/web-ui/theme.css', '@rasm/web-ui/styles/ui.css'] } });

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

export default defineConfig({ plugins: [buildDefaults(), workspace(), home, uiVite(Theme.of({})), devTools, nxTask({ readySignal: true })], optimizeDeps: { entries: [CASES], include: ['@effect/ui-devtools'] }, server: { port: 5174 } });
