import { type ComponentValue, type FunctionNode, isFunctionNode } from '@csstools/css-parser-algorithms';
import { stringify } from '@csstools/css-tokenizer';
import { Array } from 'effect';
import { type AtRule, Declaration } from 'postcss';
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

const contents = (fn: FunctionNode): string => {
    const whole = new Set(
        Value.args(fn).flatMap((arg) => {
            const [only, ...rest] = Value.significant(arg);
            return rest.length === 0 ? Array.fromNullishOr(only) : [];
        }),
    );
    return fn.value.map((child) => (isCalc(child) ? (whole.has(child) ? contents(child).trim() : `(${contents(child)})`) : serialize(child))).join('');
};

const rewrite = (node: Declaration | AtRule): Declaration | AtRule => {
    const text = Value.of(node).map(serialize).join('');
    return node instanceof Declaration ? node.assign({ value: text }) : node.assign({ params: text });
};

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
                    ? { emit: item.value.filter(isCalc).map((calc) => ({ node, message: 'rejected' as const, args: [item.getName()] as const, span: Value.at(node, Value.span(calc)), fix: () => rewrite(node) })) }
                    : {},
            ),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedCalc };
