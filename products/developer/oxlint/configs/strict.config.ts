import { defineConfig } from 'oxlint';
import recommended from '#/configs/recommended.config';
import plugin from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const strict = defineConfig({
    extends: [recommended],
    rules: Object.fromEntries(
        Object.entries(plugin.rules)
            .filter(([, { meta }]) => meta?.docs?.recommended === 'strict')
            .map(([name]) => [`rasm/${name}`, 'error']),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default strict;
