import { mathFunctionNames } from '@csstools/css-calc';
import { type ComponentValue, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenOpenParen } from '@csstools/css-tokenizer';
import { Array } from 'effect';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GROUP = { message: 'rejected', find: 'calc(@declaration-value)', replace: '(@declaration-value)' } as const;
const operand = Template.table([GROUP]);
const argument = Template.table([{ message: 'rejected', find: 'calc(@calc-sum)', replace: '@calc-sum' }, GROUP]);
const grouped = Template.table([{ message: 'rejected', find: 'calc(@declaration-value)', replace: '@declaration-value' }]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const operands = (nodes: readonly ComponentValue[], sole = argument): readonly { readonly part: ComponentValue; readonly rewrite: typeof operand }[] => {
    const parts = Value.significant(nodes);
    return parts.flatMap((part) => (isSimpleBlockNode(part) && isTokenOpenParen(part.startToken) ? operands(part.value, grouped) : [{ part, rewrite: parts.length === 1 ? sole : operand }]));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedCalc = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejected: (outer: string) => `Unexpected calc() inside ${outer}(); math functions take calc sums directly`,
    },
    options: {},
    check: ({ sheet, lexer, found }) =>
        sheet.calls(...mathFunctionNames, 'calc-size').flatMap(({ value, call }) =>
            Value.args(call)
                .flatMap((nodes) => operands(nodes))
                .flatMap(({ part, rewrite }) => Array.fromOption(rewrite(value, part, lexer)).map(({ message, edits }) => found(message, value.at(Value.span(part), edits), call.getName()))),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedCalc };
