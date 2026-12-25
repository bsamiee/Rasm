import { calc, mathFunctionNames, ParseError } from '@csstools/css-calc';
import { type ComponentValue, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenOpenParen } from '@csstools/css-tokenizer';
import { Option, Result, Schema } from 'effect';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const row = (find: string, replace: string) => ({ message: 'rejected', find, replace }) as const;

// --- [NO_INVALID_MATH]

const raise = (error: ParseError): never => {
    throw error;
};

// --- [NO_NESTED_CALC]

const operand = Template.table([row('calc(@declaration-value)', '(@declaration-value)')]);
const argument = Template.table([row('calc(@calc-sum)', '@calc-sum'), row('calc(@declaration-value)', '(@declaration-value)')]);
const grouped = Template.table([row('calc(@declaration-value)', '@declaration-value')]);

const operands = (nodes: readonly ComponentValue[], sole = argument): readonly { readonly part: ComponentValue; readonly rewrite: typeof operand }[] => {
    const parts = Value.significant(nodes);
    return parts.flatMap((part) => (isSimpleBlockNode(part) && isTokenOpenParen(part.startToken) ? operands(part.value, grouped) : [{ part, rewrite: parts.length === 1 ? sole : operand }]));
};

// --- [PREFER_SHORT_FUNCTIONS]

const short = Template.table([
    ...['linear-gradient', 'repeating-linear-gradient'].flatMap((name) => ['to bottom', '180deg', '0.5turn'].flatMap((direction) => [row(`${name}(${direction}, @declaration-value)`, `${name}(@declaration-value)`), row(`${name}(${direction} in @declaration-value)`, `${name}(in @declaration-value)`)])),
    row('max(@calc-sum1, min(@calc-sum2, @calc-sum3))', 'clamp(@calc-sum1, @calc-sum2, @calc-sum3)'),
    row('cubic-bezier(0, 0, 1, 1)', 'linear'),
    row('cubic-bezier(0.25, 0.1, 0.25, 1)', 'ease'),
    row('cubic-bezier(0.42, 0, 1, 1)', 'ease-in'),
    row('cubic-bezier(0, 0, 0.58, 1)', 'ease-out'),
    row('cubic-bezier(0.42, 0, 0.58, 1)', 'ease-in-out'),
    row('steps(1)', 'step-end'),
    ...['start', 'jump-start'].map((position) => row(`steps(1, ${position})`, 'step-start')),
    ...['end', 'jump-end'].flatMap((position) => [row(`steps(1, ${position})`, 'step-end'), row(`steps(@integer, ${position})`, 'steps(@integer)')]),
    row('scale(@declaration-value, @declaration-value)', 'scale(@declaration-value)'),
    ...['0', '0px'].map((zero) => row(`translate(@length-percentage, ${zero})`, 'translate(@length-percentage)')),
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const functions = [
    defineRule('no-invalid-math', {
        messages: { rejected: (sum: string) => `Browsers drop "${sum}", as a number and a value with a unit have no sum. Write the unit of both` },
        options: {},
        check: ({ sheet, found }) =>
            [...new Set(sheet.calls(...mathFunctionNames).map(({ value }) => value))].flatMap((value) =>
                Value.within(value.nodes, Value.isMath)
                    .filter(Value.isMath)
                    .flatMap((call) => {
                        const text = Value.text([call]);
                        const { start } = Value.span(call);
                        const fault = Result.try(() => calc(text, { onParseError: raise })).pipe(Result.getFailure, Option.filter(Schema.is(Schema.instanceOf(ParseError))));
                        return Option.toArray(fault).map(({ sourceStart, sourceEnd }) => found('rejected', value.at({ start: start + sourceStart, end: start + sourceEnd + 1 }), text.slice(sourceStart, sourceEnd + 1)));
                    }),
            ),
    }),

    defineRule('no-nested-calc', {
        fixable: true,
        messages: { rejected: (outer: string) => `Unexpected calc() inside ${outer}(); math functions take calc sums directly` },
        options: {},
        check: ({ sheet, lexer, found }) =>
            sheet
                .calls(...mathFunctionNames, 'calc-size')
                .flatMap(({ value, call }) => Value.args(call).flatMap((nodes) => operands(nodes).map((entry) => ({ ...entry, value, call }))))
                .flatMap(({ value, call, part, rewrite }) => Option.toArray(rewrite(value, part, lexer)).map(({ message, edits }) => found(message, value.on(part, edits), call.getName()))),
    }),

    defineRule('prefer-short-functions', {
        fixable: true,
        messages: { rejected: (name: string, equal: string) => `This ${name}() equals "${equal}"` },
        options: {},
        check: ({ sheet, lexer, found }) => sheet.calls(...short.callees).flatMap(({ value, call }) => Option.toArray(short(value, call, lexer)).map(({ message, edits, text }) => found(message, value.on(call, edits), call.getName(), text))),
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { functions };
