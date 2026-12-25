import { fileURLToPath } from 'node:url';
import { DevToolsVite } from '@effect/ui-devtools/node';
import { checks } from '@rasm/vite/checks';
import { readySignal } from '@rasm/vite/ready-signal';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { defineConfig, type PluginOption } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devTools: PluginOption = DevToolsVite.plugin({ dispatch: true, port: 4775, workbench: { cases: '/../../../libs/typescript/web/**/*.cases.ts', setup: [fileURLToPath(import.meta.resolve('#/root-attributes')), 'virtual:@rasm/web-ui/theme.css', '@rasm/web-ui/styles/index.css'] } });

export default defineConfig({ plugins: [checks(), ThemePlugin(Theme.default), devTools, readySignal()], optimizeDeps: { include: ['@effect/ui-devtools', 'effect/ui/html', 'effect/ui/testing'] }, server: { port: 5174 } });
