import { Array, Option, Record, Schema } from 'effect';
import { AtRule, type Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEYFRAMES_AT_RULE = /^(?:-[a-z]+-)?keyframes$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireLayer = defineRule({
    name: 'rasm/require-layer',
    messages: {
        unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
        disallowedLayer: (layer: string, selector: string) => `Unexpected @layer "${layer}" for rule "${selector}" outside allowed layers`,
        fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same stylesheet; consolidate into one block`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@layer' },
    primary: Schema.Literal(true),
    secondary: {
        allowedLayers: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        noFragmentedLayers: Schema.optionalKey(Schema.Boolean),
    },
    prepare: (_primary, secondary) => ({
        allowedLayers: secondary.allowedLayers === undefined ? Option.none<ReadonlySet<string>>() : Option.some(new Set(secondary.allowedLayers.map((name) => name.toLowerCase()))),
        noFragmentedLayers: secondary.noFragmentedLayers ?? false,
    }),
    check: ({ root, config }) => {
        const sheet = Sheet.index(root);
        const ruleFindings = sheet.rules
            .filter((rule) => rule.parent?.type !== 'rule' && !Sheet.ancestors(rule).some((ancestor) => ancestor instanceof AtRule && KEYFRAMES_AT_RULE.test(ancestor.name)))
            .flatMap((rule): readonly { readonly node: Rule; readonly message: 'unlayered' | 'disallowedLayer'; readonly args: readonly string[] }[] =>
                Option.match(Sheet.layerOf(rule), {
                    onNone: () => [{ node: rule, message: 'unlayered', args: [rule.selector] }],
                    onSome: (layer) => {
                        const prefixes = Array.scan(layer.segments(), '', (prefix, segment) => (prefix.length === 0 ? segment.toLowerCase() : `${prefix}.${segment.toLowerCase()}`)).slice(1);
                        return Option.exists(config.allowedLayers, (allowed) => !prefixes.some((candidate) => allowed.has(candidate))) ? [{ node: rule, message: 'disallowedLayer', args: [layer.name(), rule.selector] }] : [];
                    },
                }),
            );

        const fragmentedFindings = config.noFragmentedLayers
            ? Record.values(
                  Array.groupBy(
                      sheet.atRules
                          .filter((atRule) => Sheet.isLayerAtRule(atRule) && atRule.nodes !== undefined)
                          .flatMap((atRule) =>
                              Option.toArray(
                                  Option.fromNullishOr(Sheet.atRuleLayerNames(atRule)[0]).pipe(
                                      Option.map((own) => {
                                          const resolved = Option.match(Sheet.layerOf(atRule), {
                                              onNone: () => own.name(),
                                              onSome: (prefix) => prefix.concat(own).name(),
                                          });
                                          return { atRule, resolved, key: resolved.toLowerCase() };
                                      }),
                                  ),
                              ),
                          ),
                      ({ key }) => key,
                  ),
              ).flatMap((group) => group.slice(1).map(({ atRule, resolved }) => ({ node: atRule, message: 'fragmentedLayer' as const, args: [resolved] as const })))
            : [];

        return [...ruleFindings, ...fragmentedFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
