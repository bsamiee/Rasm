import syntaxPatches from '@csstools/css-syntax-patches-for-csstree' with { type: 'json' };
import { Record, Schema } from 'effect';
import type { Config } from 'stylelint';
import { blinkCompositorTraps } from '#/rules/blink-compositor-traps';
import { gridMinmax } from '#/rules/grid-minmax';
import { noDuplicateRuleBodies } from '#/rules/no-duplicate-rule-bodies';
import { noLogicalPhysicalTranslate } from '#/rules/no-logical-physical-translate';
import { noNestedCalc } from '#/rules/no-nested-calc';
import { noOverriddenDeclarations } from '#/rules/no-overridden-declarations';
import { noRawTokenLiterals } from '#/rules/no-raw-token-literals';
import { noRedundantReferences } from '#/rules/no-redundant-references';
import { noRepeatedIfExpression } from '#/rules/no-repeated-if-expression';
import { noUnknownReferences } from '#/rules/no-unknown-references';
import { noVariantLadder } from '#/rules/no-variant-ladder';
import { preferLightDark } from '#/rules/prefer-light-dark';
import { preferShortFunctions } from '#/rules/prefer-short-functions';
import { preferStatePseudoClass } from '#/rules/prefer-state-pseudo-class';
import { requireEllipsisContract } from '#/rules/require-ellipsis-contract';
import { requireLayer } from '#/rules/require-layer';
import { requireTypedProperty } from '#/rules/require-typed-property';
import { shadowDomUnits } from '#/rules/shadow-dom-units';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugins = [
    blinkCompositorTraps,
    gridMinmax,
    noDuplicateRuleBodies,
    noLogicalPhysicalTranslate,
    noNestedCalc,
    noOverriddenDeclarations,
    noRawTokenLiterals,
    noRedundantReferences,
    noRepeatedIfExpression,
    noUnknownReferences,
    noVariantLadder,
    preferLightDark,
    preferShortFunctions,
    preferStatePseudoClass,
    requireEllipsisContract,
    requireLayer,
    requireTypedProperty,
    shadowDomUnits,
];

const taraz = {
    plugins,
    languageOptions: {
        syntax: {
            atRules: {
                function: {
                    prelude: Schema.decodeUnknownSync(Schema.Struct({ prelude: Schema.String }))(syntaxPatches.next.atrules['function']).prelude.replace(/(?<parameter><function-parameter>)#\?/u, "[ $<parameter> [ ',' $<parameter> ]* ]?"),
                },
            },
        },
    },
    rules: Object.assign(
        Record.fromIterableWith(plugins, ({ ruleName }): readonly [string, true] => [ruleName, true]),
        {
            'color-named': 'never',
            'color-no-hex': true,
            'declaration-property-value-no-unknown': [true, { ignoreProperties: { '/.*/': [/(?<![\w-])--[\w-]+\(/u] } }],
            'no-unknown-custom-media': null,
            'no-unknown-custom-properties': null,
            'syntax-string-no-invalid': true,
        },
    ),
} satisfies Config;

// --- [EXPORTS] -------------------------------------------------------------------------

export default taraz;
