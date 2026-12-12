import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Schema } from 'effect';
import type { Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSET_INLINE_PROP = /^inset-inline(?:-(?:start|end))?$/iu;
const SKIP_INSET_VALUE = /^(?:auto|initial|inherit|unset|revert|revert-layer)$/iu;
const TRANSLATE_FN = /^translate(?:x|3d)?$/iu;
const DIR_VALUE = /^(?:ltr|rtl)$/iu;
const OVERRIDE_PROP = /^(?:translate|transform)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasUnguardedHorizontalPercent = (nodes: readonly ComponentValue[]): boolean => Values.collect(nodes, (node) => (isTokenNode(node) && isTokenPercentage(node.value) && node.value[4].value !== 0 ? { emit: [true], recurse: false } : {})).length > 0 && Values.varReads(nodes, { includeGuarded: true }).length === 0;

const dirPseudoInRule = (rule: Rule) => Sheet.resolvedSelector(rule).pipe(Option.flatMap((ast) => Array.findFirst(Sheet.selectorNodes(ast), (node) => (node.type === 'pseudo' && node.value.toLowerCase() === ':dir' && DIR_VALUE.test(node.nodes.toString().trim()) ? Option.some([ast, node] as const) : Option.none()))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLogicalPhysicalTranslate = defineRule({
    name: 'rasm/no-logical-physical-translate',
    messages: {
        rejected: (selector: string) => `Rule "${selector}" combines logical inline positioning with an unguarded horizontal "%" translation; add a :dir(rtl)/:dir(ltr) override or var(--...) sign expression`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_logical_properties_and_values' },
    primary: Schema.Literal(true),
    secondary: {},
    prepare: () => ({}),
    check: ({ root }) => {
        const sheet = Sheet.index(root);
        const candidates = sheet.rules.filter((rule) => {
            const decls = Sheet.ruleDeclarations(rule);
            const hasInset = decls.some((decl) => INSET_INLINE_PROP.test(decl.prop) && !SKIP_INSET_VALUE.test(decl.value.trim()));
            const hasPhysical = (decl: Declaration): boolean => {
                const prop = decl.prop.toLowerCase();
                return prop === 'translate'
                    ? hasUnguardedHorizontalPercent(Array.fromNullishOr(Values.parseDecl(decl).find((item) => !isWhiteSpaceOrCommentNode(item))))
                    : prop === 'transform' &&
                          Values.collect(Values.parseDecl(decl), (node) => {
                              const firstArg = isFunctionNode(node) && TRANSLATE_FN.test(node.getName()) ? Values.args(node)[0] : undefined;
                              return firstArg !== undefined && hasUnguardedHorizontalPercent(firstArg) ? { emit: [true], recurse: false } : {};
                          }).length > 0;
            };
            return hasInset && decls.some(hasPhysical) && Option.isNone(dirPseudoInRule(rule));
        });

        const dirOverrides =
            candidates.length === 0
                ? []
                : Array.filterMap(
                      sheet.rules,
                      Filter.fromPredicateOption((rule) => (Sheet.ruleDeclarations(rule).some((decl) => OVERRIDE_PROP.test(decl.prop)) ? dirPseudoInRule(rule).pipe(Option.map(([ast, pseudo]) => ({ rule, baseSelector: Sheet.replaceSelectorNode(ast, pseudo, '') }))) : Option.none())),
                  );
        const overriddenSelectors = new Set(dirOverrides.map(({ baseSelector }) => baseSelector));
        const overriddenAncestors = new Set(dirOverrides.flatMap(({ rule }) => Sheet.ancestors(rule)));

        return candidates.filter((rule) => !overriddenSelectors.has(Sheet.canonicalSelector(rule)) && !overriddenAncestors.has(rule)).map((rule) => ({ node: rule, message: 'rejected' as const, args: [rule.selector] as const }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLogicalPhysicalTranslate };
