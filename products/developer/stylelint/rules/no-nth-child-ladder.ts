import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Option, Record, Schema } from 'effect';
import { Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POSITIVE_INTEGER = /^\+?(?<num>[1-9]\d*)$/u;
const MATH_FN = /^(?:calc|min|max|clamp)$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNthChildLadder = defineRule({
    name: 'rasm/no-nth-child-ladder',
    messages: {
        rejected: (count: number, prop: string, selector: string) => `Found ${count} indexed :nth-* rules assigning "${prop}" on "${selector}"; collapse into one algebraic rule with sibling-index()`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/sibling-index' },
    primary: Schema.Literal(true),
    secondary: {
        minRun: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(2))),
        includeNthOfType: Schema.optionalKey(Schema.Boolean),
    },
    prepare: (_primary, secondary) => ({
        minRun: secondary.minRun ?? 3,
        allowedPseudos: new Set(secondary.includeNthOfType === true ? [':nth-child', ':nth-of-type'] : [':nth-child']),
    }),
    check: ({ root, config }) =>
        Sheet.index(root).containers.flatMap((container) => {
            const entries = (container.nodes ?? [])
                .filter((child): child is Rule => child instanceof Rule && child.selector.toLowerCase().includes(':nth-'))
                .flatMap((rule) =>
                    Sheet.parseSelector(rule).pipe(
                        Option.flatMap((ast) => {
                            const matchingPseudos = ast.nodes.length === 1 ? Sheet.selectorNodes(ast).filter((node) => node.type === 'pseudo' && config.allowedPseudos.has(node.value.toLowerCase())) : [];
                            const [target] = matchingPseudos;
                            const num = matchingPseudos.length === 1 && target?.type === 'pseudo' && target.nodes.length === 1 ? POSITIVE_INTEGER.exec(target.nodes[0]?.toString().trim() ?? '')?.groups?.['num'] : undefined;
                            return target?.type === 'pseudo' && num !== undefined ? Option.some({ baseSelector: Sheet.replaceSelectorNode(ast, target, `${target.value.toLowerCase()}(*)`), index: Number.parseInt(num, 10) }) : Option.none();
                        }),
                        Option.match({
                            onNone: () => [],
                            onSome: ({ baseSelector, index }) =>
                                Sheet.ruleDeclarations(rule)
                                    .filter((decl) => Values.collect(Values.parseDecl(decl), (node) => (isTokenNode(node) && isTokenNumeric(node.value) ? { emit: [true], recurse: false } : { recurse: isFunctionNode(node) && MATH_FN.test(node.getName()) })).length > 0)
                                    .map((decl) => ({ baseSelector, index, prop: decl.prop.toLowerCase(), value: decl.value.trim(), rule })),
                        }),
                    ),
                );

            return Record.values(Array.groupBy(entries, ({ baseSelector }) => baseSelector)).flatMap((bySelector) =>
                Record.values(Array.groupBy(bySelector, ({ prop }) => prop)).flatMap((group) => {
                    const distinctIndices = new Set(group.map(({ index }) => index));
                    const distinctValues = new Set(group.map(({ value }) => value));
                    const [first] = group;
                    return distinctIndices.size >= config.minRun && distinctValues.size >= 2 ? [{ node: first.rule, message: 'rejected' as const, args: [distinctIndices.size, first.prop, first.baseSelector] as const }] : [];
                }),
            );
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNthChildLadder };
