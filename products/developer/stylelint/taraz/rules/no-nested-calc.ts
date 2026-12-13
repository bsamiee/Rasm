import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen, isTokenOpenParen } from '@csstools/css-tokenizer';
import type { PostcssResult } from 'stylelint';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCalc = Value.isCall('calc');
const isCalcSize = Value.isCall('calc-size');

const operands = (nodes: readonly ComponentValue[], result: PostcssResult, grouped = false): readonly { readonly calc: FunctionNode; readonly unwrap: boolean }[] => {
    const parts = Value.significant(nodes);
    return parts.flatMap((part) => {
        const found = isCalc(part) && isTokenCloseParen(part.endToken) ? [{ calc: part, unwrap: parts.length === 1 && (grouped || Value.matches(result, 'calc-sum', part.value)) }] : [];
        return isSimpleBlockNode(part) && isTokenOpenParen(part.startToken) ? operands(part.value, result, true) : found;
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedCalc = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejected: (outer: string) => `Unexpected calc() inside ${outer}(); math functions take calc sums directly`,
    },
    options: {},
    check: ({ sheet, result }) =>
        Iterator.concat(sheet.declarations, sheet.atRules).flatMap((node) => {
            const value = Value.parsed(node);
            return Value.collect(value.nodes, (item) =>
                isFunctionNode(item) && (Value.isMath(item) || isCalcSize(item))
                    ? {
                          emit: Value.args(item)
                              .flatMap((argument) => operands(argument, result))
                              .map(({ calc, unwrap }) => ({
                                  node,
                                  message: 'rejected' as const,
                                  args: [item.getName()] as const,
                                  span: value.at(Value.span(calc)),
                                  fix: value.fix({ start: calc.name[2], end: calc.name[3] + 1, text: unwrap ? '' : '(' }, ...(unwrap ? [{ start: calc.endToken[2], end: calc.endToken[3] + 1, text: '' }] : [])),
                              })),
                      }
                    : {},
            );
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedCalc };
