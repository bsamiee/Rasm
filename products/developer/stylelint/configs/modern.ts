import type { Config } from 'stylelint';
import recommended from '#/configs/recommended';

// --- [COMPOSITION] ---------------------------------------------------------------------

const modern: Config = {
    extends: [recommended],
    rules: {
        'rasm/blink-compositor-traps': true,
        'rasm/no-attribute-variant-ladder': true,
        'rasm/no-nth-child-ladder': true,
        'rasm/prefer-light-dark': true,
        'rasm/require-layer': [true, { noFragmentedLayers: true }],
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default modern;
