import { fileURLToPath } from 'node:url';
import { defineConfig } from 'oxlint';
import plugin from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const recommended = defineConfig({
    jsPlugins: [fileURLToPath(import.meta.resolve('#/plugin'))],
    rules: Object.fromEntries(
        Object.entries(plugin.rules)
            .filter(([, { meta }]) => meta?.docs?.recommended === 'recommended')
            .map(([name]) => [`rasm/${name}`, 'error']),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default recommended;
