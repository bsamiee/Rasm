import { defineConfig } from 'oxlint';
import recommended from '#/configs/recommended.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const strict = defineConfig({
    extends: [recommended],
    rules: {
        'rasm/no-if-return-ladder': 'error',
        'rasm/no-local-array-mutation': 'error',
        'rasm/no-map-then-get-somes': 'error',
        'rasm/no-single-use-declaration': ['error', { strict: true }],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default strict;
