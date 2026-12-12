import { Array, Filter, Number, Option, Record, Schema } from 'effect';
import { type Container, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const BEM_MODIFIER = /^(?<block>[a-z][a-z0-9-]*)--(?<mod>[a-z0-9-]+)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractVariant = (rule: Rule, minSharedProperties: number) => {
    const decls = Sheet.ruleDeclarations(rule);
    const standardProps = new Set(decls.filter((decl) => !decl.prop.startsWith('--')).map((decl) => decl.prop.toLowerCase()));
    const displayValue = Array.findFirst(decls, (decl) => decl.prop.toLowerCase() === 'display').pipe(Option.map((decl) => decl.value.trim().toLowerCase()));
    return (standardProps.size < minSharedProperties ? Option.none() : Sheet.parseSelector(rule)).pipe(
        Option.filter((ast) => ast.nodes.length === 1),
        Option.flatMap((ast) => {
            const allNodes = Sheet.selectorNodes(ast);
            const safe = !allNodes.some((node) => node.type === 'pseudo' && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase()));
            const attr = safe ? allNodes.find((node) => node.type === 'attribute' && node.operator === '=' && node.value !== undefined && node.value.length > 0) : undefined;
            const bem = safe && attr === undefined ? allNodes.find((node) => node.type === 'class' && BEM_MODIFIER.test(node.value)) : undefined;
            const groups = bem?.type === 'class' ? BEM_MODIFIER.exec(bem.value)?.groups : undefined;
            const attrHit = attr?.type === 'attribute' && attr.value !== undefined ? { family: Sheet.replaceSelectorNode(ast, attr, `[${attr.attribute}=*]`), variantValue: attr.value } : undefined;
            const bemHit = attrHit === undefined && bem !== undefined && groups?.['block'] !== undefined && groups['mod'] !== undefined ? { family: Sheet.replaceSelectorNode(ast, bem, `.${groups['block']}--*`), variantValue: groups['mod'] } : undefined;
            return Option.fromNullishOr(attrHit ?? bemHit).pipe(Option.map((match) => ({ ...match, standardProps, displayValue, rule })));
        }),
    );
};

const containerFindings = (container: Container, config: { readonly minVariants: number; readonly minSharedProperties: number; readonly minSimilarity: number; readonly tokenLayers: ReadonlySet<string> }) => {
    const variants = Array.filterMap(
        (container.nodes ?? []).filter((child): child is Rule => child instanceof Rule && child.nodes.length >= config.minSharedProperties && (child.selector.includes('[') || child.selector.includes('--')) && !Sheet.isWithinLayer(child, config.tokenLayers)),
        Filter.fromPredicateOption((rule) => extractVariant(rule, config.minSharedProperties)),
    );
    return Array.filterMap(
        Record.values(Array.groupBy(variants, ({ family }) => family)).filter((group) => group.length >= config.minVariants),
        Filter.fromPredicateOption((group) =>
            Array.findFirst(group, (seed) => {
                const matching = group.filter((candidate) => {
                    const shared = seed.standardProps.intersection(candidate.standardProps).size;
                    return shared >= config.minSharedProperties && Option.exists(Number.divide(shared, seed.standardProps.size + candidate.standardProps.size - shared), (ratio) => ratio >= config.minSimilarity);
                });
                const distinctVariants = new Set(matching.map(({ variantValue }) => variantValue));
                return distinctVariants.size >= config.minVariants &&
                    new Set(
                        Array.filterMap(
                            matching,
                            Filter.fromPredicateOption(({ displayValue }) => displayValue),
                        ),
                    ).size <= 1
                    ? Option.some({ node: matching[0]?.rule ?? seed.rule, message: 'rejected' as const, args: [distinctVariants.size, seed.family] as const })
                    : Option.none();
            }),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAttributeVariantLadder = defineRule({
    name: 'rasm/no-attribute-variant-ladder',
    messages: { rejected: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors` },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/if' },
    primary: Schema.Literal(true),
    secondary: {
        minVariants: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(2))),
        minSharedProperties: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(1))),
        minSimilarity: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({ minVariants: secondary.minVariants ?? 3, minSharedProperties: secondary.minSharedProperties ?? 2, minSimilarity: secondary.minSimilarity ?? 0.8, tokenLayers: new Set((secondary.tokenLayers ?? ['tokens']).map((layer) => layer.toLowerCase())) }),
    check: ({ root, config }) => Sheet.index(root).containers.flatMap((container) => containerFindings(container, config)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAttributeVariantLadder };
