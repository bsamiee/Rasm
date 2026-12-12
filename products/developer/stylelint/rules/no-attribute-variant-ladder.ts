import { Array, Number, Option, Record, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const BEM_MODIFIER = /^(?<block>[a-z][a-z0-9-]*)--(?<mod>[a-z0-9-]+)$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAttributeVariantLadder = defineRule({
    name: 'rasm/no-attribute-variant-ladder',
    messages: {
        rejected: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/if' },
    primary: Schema.Literal(true),
    secondary: {
        minVariants: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(2))),
        minSharedProperties: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(1))),
        minSimilarity: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        minVariants: secondary.minVariants ?? 3,
        minSharedProperties: secondary.minSharedProperties ?? 2,
        minSimilarity: secondary.minSimilarity ?? 0.8,
        tokenLayers: new Set((secondary.tokenLayers ?? ['tokens']).map((layer) => layer.toLowerCase())),
    }),
    check: ({ root, config }) => {
        const sheet = Sheet.index(root);
        const candidateRules = sheet.rules.filter((rule) => rule.nodes.length >= config.minSharedProperties && (rule.selector.includes('[') || rule.selector.includes('--')) && !Sheet.isWithinLayer(rule, config.tokenLayers));
        const containerMap = candidateRules.length === 0 ? new Map<unknown, string>() : new Map(sheet.containers.map((container, id) => [container, String(id)] as const));
        const variants = candidateRules.flatMap((rule) => {
            const decls = Sheet.ruleDeclarations(rule);
            const standardProps = new Set(decls.filter((decl) => !decl.prop.startsWith('--')).map((decl) => decl.prop.toLowerCase()));
            const displayValue = Array.findFirst(decls, (decl) => (/^display$/iu.test(decl.prop) ? Option.some(decl.value.trim().toLowerCase()) : Option.none()));
            const containerId = rule.parent === undefined ? '-1' : (containerMap.get(rule.parent) ?? '-1');
            return Option.toArray(
                (standardProps.size < config.minSharedProperties ? Option.none() : Sheet.parseSelector(rule)).pipe(
                    Option.filter((ast) => ast.nodes.length === 1),
                    Option.flatMap((ast) => {
                        const allNodes = Sheet.selectorNodes(ast);
                        return allNodes.some((node) => node.type === 'pseudo' && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase()))
                            ? Option.none()
                            : Array.findFirst(allNodes, (node) => (node.type === 'attribute' && node.operator === '=' && node.value !== undefined && node.value.length > 0 ? Option.some({ family: Sheet.replaceSelectorNode(ast, node, `[${node.attribute}=*]`), variantValue: node.value }) : Option.none())).pipe(
                                  Option.orElse(() =>
                                      Array.findFirst(allNodes, (node) => {
                                          const groups = node.type === 'class' ? BEM_MODIFIER.exec(node.value)?.groups : undefined;
                                          return groups?.['block'] !== undefined && groups['mod'] !== undefined ? Option.some({ family: Sheet.replaceSelectorNode(ast, node, `.${groups['block']}--*`), variantValue: groups['mod'] }) : Option.none();
                                      }),
                                  ),
                              );
                    }),
                    Option.map(({ family, variantValue }) => ({ containerId, family, variantValue, standardProps, displayValue, rule })),
                ),
            );
        });

        return Record.values(Array.groupBy(variants, ({ containerId }) => containerId)).flatMap((byContainer) =>
            Record.values(Array.groupBy(byContainer, ({ family }) => family)).flatMap((group) =>
                group.length < config.minVariants
                    ? []
                    : Option.toArray(
                          Array.findFirst(group, (seed) => {
                              const matching = group.filter((candidate) => {
                                  const shared = seed.standardProps.intersection(candidate.standardProps).size;
                                  return shared >= config.minSharedProperties && Option.getOrElse(Number.divide(shared, seed.standardProps.union(candidate.standardProps).size), () => 0) >= config.minSimilarity;
                              });
                              const distinctVariants = new Set(matching.map(({ variantValue }) => variantValue));
                              const displayModes = new Set(matching.flatMap(({ displayValue }) => Option.toArray(displayValue)));
                              return distinctVariants.size >= config.minVariants && displayModes.size <= 1 ? Option.some({ node: matching[0]?.rule ?? seed.rule, message: 'rejected' as const, args: [distinctVariants.size, seed.family] as const }) : Option.none();
                          }),
                      ),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAttributeVariantLadder };
