import { type ComponentValue, type FunctionNode, isFunctionNode } from '@csstools/css-parser-algorithms';
import { stringify } from '@csstools/css-tokenizer';
import { Array, Filter, Option, pipe } from 'effect';
import { Declaration } from 'postcss';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCalc = Value.isCall('calc');

const serialize = (node: ComponentValue): string =>
    Value.match(node, {
        onFunction: (fn) => `${stringify(fn.name)}${Value.isMath(fn) ? contents(fn) : fn.value.map(serialize).join('')}${stringify(fn.endToken)}`,
        onBlock: (block) => `${stringify(block.startToken)}${block.value.map(serialize).join('')}${stringify(block.endToken)}`,
        onOther: () => node.toString(),
    });

const contents = (fn: FunctionNode): string =>
    pipe(
        new Set(
            Array.filterMap(
                Value.args(fn),
                Filter.fromPredicateOption((arg: readonly ComponentValue[]) => Option.liftPredicate(Value.significant(arg), (nodes) => nodes.length === 1).pipe(Option.flatMap(Array.head))),
            ),
        ),
        (whole) =>
            fn.value
                .map((child) =>
                    Option.liftPredicate(child, isCalc).pipe(
                        Option.map((calc) => (whole.has(calc) ? contents(calc).trim() : `(${contents(calc)})`)),
                        Option.getOrElse(() => serialize(child)),
                    ),
                )
                .join(''),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedCalc = LintRule.make({
    name: 'no-nested-calc',
    url: 'https://drafts.csswg.org/css-values-4/#calc-syntax',
    fixable: true,
    messages: {
        rejected: (outer: string) => `Unexpected calc() inside ${outer}(); math functions take calc sums directly`,
    },
    options: {},
    compile: (options) => options,
    check: ({ sheet }) =>
        [...sheet.declarations, ...sheet.atRules].flatMap((node) =>
            Value.collect(Value.of(node), (item) =>
                isFunctionNode(item) && Value.isMath(item)
                    ? {
                          emit: item.value.filter(isCalc).map((calc) => ({
                              node,
                              message: 'rejected' as const,
                              args: [item.getName()] as const,
                              span: Value.at(node, Value.span(calc)),
                              fix: () => pipe(Value.of(node).map(serialize).join(''), (text) => node.assign(node instanceof Declaration ? { value: text } : { params: text })),
                          })),
                      }
                    : {},
            ),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedCalc };
