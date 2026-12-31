import syntaxPatches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import { Record, Schema } from 'effect';
import type { Config } from 'stylelint';
import { animations } from '#/rules/animations';
import { cascade } from '#/rules/cascade';
import { conditions } from '#/rules/conditions';
import { customProperties } from '#/rules/custom-properties';
import { duplicates } from '#/rules/duplicates';
import { functions } from '#/rules/functions';
import { layout } from '#/rules/layout';
import { painting } from '#/rules/painting';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugins = [...animations, ...cascade, ...conditions, ...customProperties, ...duplicates, ...functions, ...layout, ...painting];
const { prelude } = Schema.decodeUnknownSync(Schema.Struct({ prelude: Schema.String }))(syntaxPatches.next.atrules['function']);
const config = {
    plugins,
    languageOptions: { syntax: { atRules: { function: { prelude: prelude.replace(/(?<parameter><function-parameter>)#\?/v, "[ $<parameter> [ ',' $<parameter> ]* ]?") } } } },
    rules: {
        ...Record.fromIterableWith(plugins, ({ ruleName }) => [ruleName, true] as const),
        'color-named': 'never',
        'color-no-hex': true,
        'declaration-property-value-no-unknown': [true, { ignoreProperties: { '/.*/': [/(?<![\w\-])--[\w\-]+\(/v] } }],
        'no-unknown-custom-media': null,
        'no-unknown-custom-properties': null,
        'syntax-string-no-invalid': true,
    },
} satisfies Config;

// --- [EXPORTS] -------------------------------------------------------------------------

export default config;
