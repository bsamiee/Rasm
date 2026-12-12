import { isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Option, type Record, Schema } from 'effect';
import { type Declaration, Rule } from 'postcss';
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
const DISCRETE_TRANSITION_PROPS = new Set(['display', 'overlay', 'content-visibility']);
const CONTAINER_QUERY_KEYWORDS = new Set(['not', 'and', 'or']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasMatchingIdent = (decl: Declaration, predicate: (value: string) => boolean): boolean => Values.parseDecl(decl).some((item) => isTokenNode(item) && isTokenIdent(item.value) && predicate(item.value[4].value.toLowerCase()));

const isNonKeyword = (decl: Declaration): boolean => !CSS_WIDE_OR_NONE.test(decl.value.trim());

const isOpacityTransition = (decl: Declaration): boolean => /opacity/iu.test(decl.value) && hasMatchingIdent(decl, (value) => value === 'opacity');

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
    secondary: {
        nestedBackdropFilter: Schema.optionalKey(Schema.Boolean),
        shadowRootAtProperty: Schema.optionalKey(Schema.Boolean),
        unboundedFieldSizing: Schema.optionalKey(Schema.Boolean),
        startingStyleDiscrete: Schema.optionalKey(Schema.Boolean),
        scrollStateWithoutContainer: Schema.optionalKey(Schema.Boolean),
        allowSharedSheets: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        nestedBackdropFilter: secondary.nestedBackdropFilter ?? true,
        shadowRootAtProperty: secondary.shadowRootAtProperty ?? true,
        unboundedFieldSizing: secondary.unboundedFieldSizing ?? true,
        startingStyleDiscrete: secondary.startingStyleDiscrete ?? true,
        scrollStateWithoutContainer: secondary.scrollStateWithoutContainer ?? true,
        isAllowedSharedSheet: Values.compileMatcher(secondary.allowSharedSheets ?? []),
    }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);

        const backdropFindings = config.nestedBackdropFilter
            ? sheet.declarations
                  .filter((decl) => /^backdrop-filter$/iu.test(decl.prop) && isNonKeyword(decl))
                  .flatMap((declaration) => {
                      const ancestorDecls = Sheet.ancestors(declaration)
                          .slice(1)
                          .filter((node): node is Rule => node instanceof Rule && !Sheet.selectorPseudos(node).some((pseudo) => PSEUDO_ELEMENT_WORKAROUND.has(pseudo.value.toLowerCase())))
                          .flatMap(Sheet.ruleDeclarations);
                      return Option.toArray(Array.findFirst(ancestorDecls, (decl) => (ISOLATING_CHECKS[decl.prop.toLowerCase()]?.(decl) === true ? Option.some({ node: declaration, message: 'nestedBackdropFilter' as const, args: [decl.prop] as const }) : Option.none())));
                  })
            : [];

        const filePath = root.source?.input.file ?? '';
        const shadowPropertyFindings =
            config.shadowRootAtProperty && sheet.hasShadowScope && !(filePath.length > 0 && config.isAllowedSharedSheet(filePath))
                ? sheet.atRules.filter((atRule) => /^property$/iu.test(atRule.name)).map((atRule) => ({ node: atRule, message: 'shadowRootAtProperty' as const, args: [Option.getOrElse(Sheet.propertyName(atRule), () => atRule.params.trim())] as const }))
                : [];

        const fieldSizingFindings = config.unboundedFieldSizing
            ? sheet.declarations
                  .filter((decl): decl is Declaration & { readonly parent: Rule } => /^field-sizing$/iu.test(decl.prop) && /^content$/iu.test(decl.value.trim()) && decl.parent instanceof Rule)
                  .flatMap((declaration) => {
                      const rule = declaration.parent;
                      const hasNestedRef = rule.parent instanceof Rule || Option.exists(Sheet.parseSelector(rule), (ast) => Sheet.selectorNodes(ast).some((node) => node.type === 'nesting'));
                      const candidateDecls = [rule, ...(hasNestedRef ? Sheet.ancestors(rule).filter((ancestor): ancestor is Rule => ancestor instanceof Rule) : []), ...(sheet.rulesByCanonicalSelector().get(Sheet.canonicalSelector(rule)) ?? []).filter((other) => other !== rule)].flatMap(Sheet.ruleDeclarations);
                      const bounded = candidateDecls.some((decl) => {
                          const prop = decl.prop.toLowerCase();
                          const isMax = MAX_SIZE_PROPS.has(prop) && isNonKeyword(decl);
                          const parsed = !isMax && BOUNDABLE_SIZE_PROPS.has(prop) ? Values.parseDecl(decl) : [];
                          return isMax || Values.collect(parsed, (node) => (isFunctionNode(node) && /^(?:min|clamp)$/iu.test(node.getName()) ? { emit: [true], recurse: false } : {})).length > 0 || parsed.some((node) => isTokenNode(node) && isTokenPercentage(node.value));
                      });
                      return bounded ? [] : [{ node: declaration, message: 'unboundedFieldSizing' as const, args: [] as const }];
                  })
            : [];

        const startingStyleFindings = config.startingStyleDiscrete
            ? sheet.atRules
                  .filter((atRule) => /^starting-style$/iu.test(atRule.name))
                  .flatMap((atRule) => {
                      const targetRules: readonly Rule[] =
                          atRule.parent instanceof Rule ? [atRule.parent] : (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((nested) => (sheet.rulesByCanonicalSelector().get(Sheet.canonicalSelector(nested)) ?? []).filter((other) => other !== nested));
                      const transitionDecls = targetRules
                          .map(Sheet.ruleDeclarations)
                          .filter((decls) => !Values.hasAllowDiscrete(decls))
                          .flat()
                          .filter((decl) => /^transition(?:-property)?$/iu.test(decl.prop));
                      return Option.toArray(
                          Array.findFirst(transitionDecls, (decl) => {
                              const parsed = Values.parseDecl(decl);
                              const hasInlineAllowDiscrete = parsed.some((item) => isTokenNode(item) && isTokenIdent(item.value) && /^allow-discrete$/iu.test(item.value[4].value));
                              return hasInlineAllowDiscrete
                                  ? Option.none()
                                  : Array.findFirst(parsed, (item) =>
                                        isTokenNode(item) && isTokenIdent(item.value) && DISCRETE_TRANSITION_PROPS.has(item.value[4].value.toLowerCase()) ? Option.some({ node: atRule, message: 'startingStyleDiscrete' as const, args: [item.value[4].value.toLowerCase()] as const }) : Option.none(),
                                    );
                          }),
                      );
                  })
            : [];

        const unnamedScrollQueries = config.scrollStateWithoutContainer
            ? sheet.atRules.filter((atRule) => {
                  const parsed = /^container$/iu.test(atRule.name) && /scroll-state\(/iu.test(atRule.params) ? Values.parse(atRule.params) : [];
                  const hasScrollState = Values.collect(parsed, (node) => (isFunctionNode(node) && /^scroll-state$/iu.test(node.getName()) ? { emit: [true], recurse: false } : {})).length > 0;
                  const firstSignificant = parsed.find((item) => !isWhiteSpaceOrCommentNode(item));
                  const hasContainerName = firstSignificant !== undefined && isTokenNode(firstSignificant) && isTokenIdent(firstSignificant.value) && !CONTAINER_QUERY_KEYWORDS.has(firstSignificant.value[4].value.toLowerCase());
                  return hasScrollState && !hasContainerName;
              })
            : [];
        const scrollStateFindings = unnamedScrollQueries.length === 0 || Sheet.resolve(root, result.stylelint.referenceRoots).hasScrollStateContainer ? [] : unnamedScrollQueries.map((atRule) => ({ node: atRule, message: 'scrollStateWithoutContainer' as const, args: [] as const }));

        return [...backdropFindings, ...shadowPropertyFindings, ...fieldSizingFindings, ...startingStyleFindings, ...scrollStateFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { blinkCompositorTraps };
