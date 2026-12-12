import type { Config } from 'stylelint';
import plugins from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const recommended: Config = {
    plugins: [...plugins],
    languageOptions: { syntax: { atRules: { function: { prelude: "<function-token> [ <function-parameter> [ ',' <function-parameter> ]* ]? ','? ) [ returns <css-type> ]?" } } } },
    rules: {
        'declaration-property-value-no-unknown': [true, { ignoreProperties: { '/.*/': [String.raw`/--[a-z0-9_-]+\(/i`] } }],
        'no-unknown-custom-media': null,
        'no-unknown-custom-properties': null,
        'rasm/grid-minmax': true,
        'rasm/no-raw-token-literals': [true, { ignoreColorSyntaxes: ['hex', 'named'] }],
        'rasm/no-unknown-custom-media': true,
        'rasm/no-unknown-custom-properties': true,
        'rasm/no-unknown-functions': true,
        'rasm/require-layer': true,
        'rasm/require-typed-property': true,
        'rasm/shadow-dom-units': [{ '/^(font|font-size|line-height)$/i': ['px'] }, { isolated: { '/.*/': ['rem', 'rlh'] } }],
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default recommended;
