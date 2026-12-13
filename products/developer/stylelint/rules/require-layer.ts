import { Array, Option, Record, Schema } from 'effect';
import { AtRule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEYFRAMES_AT_RULE = /^(?:-[a-z]+-)?keyframes$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireLayer = defineRule({
    name: 'rasm/require-layer',
    messages: {
        unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
        unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement, so it lands last and outranks every declared layer; name a declared layer`,
        fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same stylesheet; consolidate into one block`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@layer' },
    primary: Schema.Literal(true),
    secondary: { noFragmentedLayers: Schema.optionalKey(Schema.Boolean) },
    prepare: (_primary, secondary) => ({ noFragmentedLayers: secondary.noFragmentedLayers ?? false }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        const blocks = sheet.atRules.flatMap((atRule) => (Sheet.isLayerAtRule(atRule) && atRule.nodes !== undefined ? Array.fromNullishOr(Sheet.atRuleLayerNames(atRule)[0]).map((name) => ({ atRule, steps: Sheet.layerSteps(atRule, name) })) : []));
        return [
            ...sheet.rules.filter((rule) => rule.parent?.type !== 'rule' && Option.isNone(Sheet.layerOf(rule)) && !Sheet.ancestors(rule).some((ancestor) => ancestor instanceof AtRule && KEYFRAMES_AT_RULE.test(ancestor.name))).map((rule) => ({ node: rule, message: 'unlayered' as const, args: [rule.selector] as const })),
            ...blocks.flatMap(({ atRule, steps }) =>
                Option.toArray(resolved.unorderedLayer(steps)).map((layer) => ({ node: atRule, message: 'unordered' as const, args: [layer] as const, span: { start: Values.atRuleParamOffset(atRule), end: Values.atRuleParamOffset(atRule) + atRule.params.length } })),
            ),
            ...(config.noFragmentedLayers ? Record.values(Array.groupBy(blocks, ({ steps }) => Array.lastNonEmpty(steps))).flatMap((group) => group.slice(1).map(({ atRule, steps }) => ({ node: atRule, message: 'fragmentedLayer' as const, args: [Array.lastNonEmpty(steps)] as const }))) : []),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
