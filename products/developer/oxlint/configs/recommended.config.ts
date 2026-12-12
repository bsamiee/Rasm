import { fileURLToPath } from 'node:url';
import { defineConfig } from 'oxlint';
import plugin from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    jsPlugins: [fileURLToPath(import.meta.resolve('#/plugin'))],
    rules: Object.fromEntries(Object.keys(plugin.rules).map((name) => [`rasm/${name}`, 'error'])),
});
