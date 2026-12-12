import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Record, Schema } from 'effect';
import { type Declaration, type Node, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CSS_WIDE_OR_NONE = /^(?:none|initial|inherit|unset|revert|revert-layer)$/iu;
const PSEUDO_ELEMENT_WORKAROUND = new Set(['::before', '::after', ':before', ':after']);
const ISOLATING_WILL_CHANGE = new Set(['transform', 'opacity', 'filter']);
const ISOLATING_CONTAIN = new Set(['paint', 'strict', 'content']);
const MAX_SIZE_PROPS = new Set(['max-inline-size', 'max-block-size', 'max-width', 'max-height']);
const BOUNDABLE_SIZE_PROPS = new Set(['inline-size', 'block-size', 'width', 'height']);
const BOUNDING_MATH_FNS = new Set(['min', 'clamp']);
const SCROLL_STATE_FNS = new Set(['scroll-state']);
const TRANSITION_PROPS = new Set(['transition', 'transition-property']);
const DISCRETE_TRANSITION_PROPS = new Set(['display', 'overlay', 'content-visibility']);
const CONTAINER_QUERY_KEYWORDS = new Set(['not', 'and', 'or']);
const DEFAULT_TRAPS = { nestedBackdropFilter: true, shadowRootAtProperty: true, unboundedFieldSizing: true, startingStyleDiscrete: true, scrollStateWithoutContainer: true } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const identLower = (node: ComponentValue): Option.Option<string> => (isTokenNode(node) && isTokenIdent(node.value) ? Option.some(node.value[4].value.toLowerCase()) : Option.none());
const hasMatchingIdent = (decl: Declaration, predicate: (value: string) => boolean): boolean => Values.parseDecl(decl).some((item) => Option.exists(identLower(item), predicate));
const isNonKeyword = (decl: Declaration): boolean => !CSS_WIDE_OR_NONE.test(decl.value.trim());
const isOpacityTransition = (decl: Declaration): boolean => decl.value.toLowerCase().includes('opacity') && hasMatchingIdent(decl, (value) => value === 'opacity');
const hasFunction = (nodes: readonly ComponentValue[], names: ReadonlySet<string>): boolean => Values.collect(nodes, (node) => (isFunctionNode(node) && names.has(node.getName().toLowerCase()) ? { emit: [true], recurse: false } : {})).length > 0;
const ancestorRules = (node: Node): readonly Rule[] => Sheet.ancestors(node).filter((ancestor): ancestor is Rule => ancestor instanceof Rule);
const siblingRules = (sheet: ReturnType<typeof Sheet.index>, rule: Rule): readonly Rule[] => (sheet.rulesByCanonicalSelector().get(Sheet.canonicalSelector(rule)) ?? []).filter((other) => other !== rule);

const ISOLATING_CHECKS: Record.ReadonlyRecord<string, (decl: Declaration) => boolean> = {
    'backdrop-filter': isNonKeyword,
    mask: isNonKeyword,
    'mask-image': isNonKeyword,
    'clip-path': isNonKeyword,
    opacity: (decl) => Values.parseDecl(decl).some((item) => isTokenNode(item) && ((isTokenNumber(item.value) && item.value[4].value < 1) || (isTokenPercentage(item.value) && item.value[4].value < 100))),
    transition: isOpacityTransition,
    'transition-property': isOpacityTransition,
    animation: isOpacityTransition,
    'will-change': (decl) => hasMatchingIdent(decl, (value) => ISOLATING_WILL_CHANGE.has(value)),
    contain: (decl) => hasMatchingIdent(decl, (value) => ISOLATING_CONTAIN.has(value)),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const blinkCompositorTraps = defineRule({
    name: 'rasm/blink-compositor-traps',
    messages: {
        nestedBackdropFilter: (ancestorProp: string) => `Nested backdrop-filter inside ancestor "${ancestorProp}" breaks Blink compositor readback; isolate blur on ::before/::after`,
        shadowRootAtProperty: (prop: string) => `@property "${prop}" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet`,
        unboundedFieldSizing: () => `"field-sizing: content" without max-inline-size/max-block-size or min()/clamp() allows unbounded input expansion`,
        startingStyleDiscrete: (prop: string) => `@starting-style transitions discrete property "${prop}" without "allow-discrete"`,
        scrollStateWithoutContainer: () => `Unnamed @container scroll-state() has no matching "container-type: scroll-state" declaration`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter' },
    primary: Schema.Literal(true),
    secondary: { ...Record.map(DEFAULT_TRAPS, () => Schema.optionalKey(Schema.Boolean)), allowSharedSheets: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, { allowSharedSheets, ...toggles }) => ({ ...DEFAULT_TRAPS, ...toggles, isAllowedSharedSheet: Values.compileMatcher(allowSharedSheets ?? []) }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const filePath = root.source?.input.file ?? '';
        const backdropFindings = config.nestedBackdropFilter
            ? Array.filterMap(
                  sheet.declarations.filter((decl) => decl.prop.toLowerCase() === 'backdrop-filter' && isNonKeyword(decl)),
                  Filter.fromPredicateOption((declaration) => {
                      const ancestorDecls = ancestorRules(declaration.parent ?? declaration)
                          .filter((node) => !Sheet.selectorPseudos(node).some((pseudo) => PSEUDO_ELEMENT_WORKAROUND.has(pseudo.value.toLowerCase())))
                          .flatMap(Sheet.ruleDeclarations);
                      return Array.findFirst(ancestorDecls, (decl) => ISOLATING_CHECKS[decl.prop.toLowerCase()]?.(decl) === true).pipe(Option.map((decl) => ({ node: declaration, message: 'nestedBackdropFilter' as const, args: [decl.prop] as const })));
                  }),
              )
            : [];
        const shadowPropertyFindings =
            config.shadowRootAtProperty && sheet.hasShadowScope && !(filePath.length > 0 && config.isAllowedSharedSheet(filePath))
                ? sheet.atRules.filter((atRule) => atRule.name.toLowerCase() === 'property').map((atRule) => ({ node: atRule, message: 'shadowRootAtProperty' as const, args: [Option.getOrElse(Sheet.propertyName(atRule), () => atRule.params.trim())] as const }))
                : [];
        const fieldSizingFindings = config.unboundedFieldSizing
            ? sheet.declarations
                  .filter((decl): decl is Declaration & { readonly parent: Rule } => decl.prop.toLowerCase() === 'field-sizing' && decl.value.trim().toLowerCase() === 'content' && decl.parent instanceof Rule)
                  .flatMap((declaration) => {
                      const rule = declaration.parent;
                      const hasNestedRef = rule.parent instanceof Rule || Option.exists(Sheet.parseSelector(rule), (ast) => Sheet.selectorNodes(ast).some((node) => node.type === 'nesting'));
                      const candidateDecls = [rule, ...(hasNestedRef ? ancestorRules(rule) : []), ...siblingRules(sheet, rule)].flatMap(Sheet.ruleDeclarations);
                      const bounded = candidateDecls.some((decl) => {
                          const lower = decl.prop.toLowerCase();
                          const parsed = BOUNDABLE_SIZE_PROPS.has(lower) ? Values.parseDecl(decl) : [];
                          return (MAX_SIZE_PROPS.has(lower) && isNonKeyword(decl)) || (parsed.length > 0 && (hasFunction(parsed, BOUNDING_MATH_FNS) || parsed.some((node) => isTokenNode(node) && isTokenPercentage(node.value))));
                      });
                      return bounded ? [] : [{ node: declaration, message: 'unboundedFieldSizing' as const, args: [] as const }];
                  })
            : [];
        const startingStyleFindings = config.startingStyleDiscrete
            ? Array.filterMap(
                  sheet.atRules.filter((atRule) => atRule.name.toLowerCase() === 'starting-style'),
                  Filter.fromPredicateOption((atRule) => {
                      const targetRules = atRule.parent instanceof Rule ? [atRule.parent] : (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((nested) => siblingRules(sheet, nested));
                      const transitionDecls = targetRules.flatMap((rule) => {
                          const decls = Sheet.ruleDeclarations(rule);
                          return Values.hasAllowDiscrete(decls) ? [] : decls.filter((decl) => TRANSITION_PROPS.has(decl.prop.toLowerCase()) && !hasMatchingIdent(decl, (value) => value === 'allow-discrete'));
                      });
                      return Array.findFirst(transitionDecls.flatMap(Values.parseDecl), (item) => Option.filter(identLower(item), (value) => DISCRETE_TRANSITION_PROPS.has(value))).pipe(Option.map((prop) => ({ node: atRule, message: 'startingStyleDiscrete' as const, args: [prop] as const })));
                  }),
              )
            : [];
        const unnamedScrollQueries = config.scrollStateWithoutContainer
            ? sheet.atRules.filter((atRule) => {
                  const parsed = atRule.name.toLowerCase() === 'container' && atRule.params.toLowerCase().includes('scroll-state(') ? Values.parseParams(atRule) : [];
                  const firstSignificant = parsed.find((item) => !isWhiteSpaceOrCommentNode(item));
                  return hasFunction(parsed, SCROLL_STATE_FNS) && !(firstSignificant !== undefined && Option.exists(identLower(firstSignificant), (value) => !CONTAINER_QUERY_KEYWORDS.has(value)));
              })
            : [];
        const scrollStateFindings = unnamedScrollQueries.length === 0 || Sheet.resolve(root, result.stylelint.referenceRoots).hasScrollStateContainer ? [] : unnamedScrollQueries.map((atRule) => ({ node: atRule, message: 'scrollStateWithoutContainer' as const, args: [] as const }));
        return [...backdropFindings, ...shadowPropertyFindings, ...fieldSizingFindings, ...startingStyleFindings, ...scrollStateFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { blinkCompositorTraps };
