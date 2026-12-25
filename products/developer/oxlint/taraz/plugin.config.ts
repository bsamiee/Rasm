import { fileURLToPath } from 'node:url';
import { defineConfig } from 'oxlint';
import plugin from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = defineConfig({
    jsPlugins: [fileURLToPath(import.meta.resolve('#/plugin'))],
    rules: { ...Object.fromEntries(Object.keys(plugin.rules).map((name) => [`${plugin.meta.name}/${name}`, 'error'] as const)), 'no-nested-ternary': 'error', 'oxc/no-accumulating-spread': 'error', 'oxc/no-barrel-file': 'off', 'typescript/array-type': 'error', 'typescript/strict-void-return': 'error' },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default config;
