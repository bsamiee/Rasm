import type { Plugin } from 'stylelint';
import { blinkCompositorTraps } from '#/rules/blink-compositor-traps';
import { gridMinmax } from '#/rules/grid-minmax';
import { noAttributeVariantLadder } from '#/rules/no-attribute-variant-ladder';
import { noLogicalPhysicalTranslate } from '#/rules/no-logical-physical-translate';
import { noNthChildLadder } from '#/rules/no-nth-child-ladder';
import { noRawTokenLiterals } from '#/rules/no-raw-token-literals';
import { noRepeatedIfExpression } from '#/rules/no-repeated-if-expression';
import { noUnknownCustomMedia } from '#/rules/no-unknown-custom-media';
import { noUnknownCustomProperties } from '#/rules/no-unknown-custom-properties';
import { noUnknownFunctions } from '#/rules/no-unknown-functions';
import { preferLightDark } from '#/rules/prefer-light-dark';
import { requireEllipsisContract } from '#/rules/require-ellipsis-contract';
import { requireLayer } from '#/rules/require-layer';
import { requireTypedProperty } from '#/rules/require-typed-property';
import { shadowDomUnits } from '#/rules/shadow-dom-units';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugins: readonly Plugin[] = [
    blinkCompositorTraps,
    gridMinmax,
    noAttributeVariantLadder,
    noLogicalPhysicalTranslate,
    noNthChildLadder,
    noRawTokenLiterals,
    noRepeatedIfExpression,
    noUnknownCustomMedia,
    noUnknownCustomProperties,
    noUnknownFunctions,
    preferLightDark,
    requireEllipsisContract,
    requireLayer,
    requireTypedProperty,
    shadowDomUnits,
];

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugins;
