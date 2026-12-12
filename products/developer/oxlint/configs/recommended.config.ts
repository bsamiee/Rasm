import { fileURLToPath } from 'node:url';
import { defineConfig } from 'oxlint';
import plugin from '#/plugin';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRICT = new Set(['no-if-return-ladder', 'no-local-array-mutation', 'no-map-then-get-somes']);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    jsPlugins: [fileURLToPath(import.meta.resolve('#/plugin'))],
    rules: Object.fromEntries(
        Object.keys(plugin.rules)
            .filter((name) => !STRICT.has(name))
            .map((name) => [`rasm/${name}`, 'error']),
    ),
});
