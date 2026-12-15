import { fileURLToPath } from 'node:url';
import { defineConfig } from 'oxlint';
import plugin from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = defineConfig({ jsPlugins: [fileURLToPath(import.meta.resolve('#/plugin'))], rules: { ...Object.fromEntries(Object.keys(plugin.rules).map((name) => [`${plugin.meta.name}/${name}`, 'error'] as const)), 'oxc/no-barrel-file': 'off' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export default config;
