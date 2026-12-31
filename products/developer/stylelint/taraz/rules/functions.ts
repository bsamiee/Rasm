import { calc, mathFunctionNames, ParseError } from '@csstools/css-calc';
import { type ComponentValue, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenOpenParen } from '@csstools/css-tokenizer';
import { Function, Option, type Predicate, Result, Schema } from 'effect';
import { Nodes } from '#/ast/nodes';
import type { Stylesheet } from '#/ast/stylesheet';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const createRow = (find: string, replace: string) => ({ message: 'rejected', find, replace }) as const;

const expressions = (sheet: Stylesheet, names: readonly string[], boundary: Predicate.Predicate<ComponentValue> = Function.constFalse) => {
    const values = new Set(sheet.calls(...names).map(({ value }) => value));
    const compared = new Set(sheet.calls('style').flatMap(({ call }) => Value.reads([call]).map(({ name }) => name)));
    const isQuery = Value.isCall('style', 'supports');
    const matches = Value.isCall(...names);
    return [...values]
        .filter(({ node }) => !Nodes.isAt('supports')(node) && !(Nodes.isDeclaration(node) && compared.has(Nodes.property(node))))
        .flatMap((value) =>
            Value.within(value.nodes, (node) => isQuery(node) || boundary(node))
                .filter(matches)
                .map((call) => ({ value, call })),
        );
};

// --- [NO_INVALID_MATH]

const isParseError = Schema.is(Schema.instanceOf(ParseError));

const throwError = (error: ParseError): never => {
    throw error;
};

// --- [NO_NESTED_CALC]

const grouped = createRow('calc(@declaration-value)', '(@declaration-value)');
const operandTemplates = Template.table([grouped]);
const argumentTemplates = Template.table([createRow('calc(@calc-sum)', '@calc-sum'), grouped]);
const groupTemplates = Template.table([createRow('calc(@declaration-value)', '@declaration-value')]);

const collectOperands = (nodes: readonly ComponentValue[], sole = argumentTemplates): readonly { readonly part: ComponentValue; readonly rewrite: typeof operandTemplates }[] => {
    const parts = Value.significant(nodes);
    return parts.flatMap((part) => (isSimpleBlockNode(part) && isTokenOpenParen(part.startToken) ? collectOperands(part.value, groupTemplates) : [{ part, rewrite: parts.length === 1 ? sole : operandTemplates }]));
};

// --- [PREFER_SHORT_FUNCTIONS]

const shortTemplates = Template.table([
    ...['linear-gradient', 'repeating-linear-gradient'].flatMap((name) => ['to bottom', '180deg', '0.5turn'].flatMap((direction) => [createRow(`${name}(${direction}, @declaration-value)`, `${name}(@declaration-value)`), createRow(`${name}(${direction} in @declaration-value)`, `${name}(in @declaration-value)`)])),
    createRow('max(@calc-sum1, min(@calc-sum2, @calc-sum3))', 'clamp(@calc-sum1, @calc-sum2, @calc-sum3)'),
    createRow('cubic-bezier(0, 0, 1, 1)', 'linear'),
    createRow('cubic-bezier(0.25, 0.1, 0.25, 1)', 'ease'),
    createRow('cubic-bezier(0.42, 0, 1, 1)', 'ease-in'),
    createRow('cubic-bezier(0, 0, 0.58, 1)', 'ease-out'),
    createRow('cubic-bezier(0.42, 0, 0.58, 1)', 'ease-in-out'),
    createRow('steps(1)', 'step-end'),
    ...['start', 'jump-start'].map((position) => createRow(`steps(1, ${position})`, 'step-start')),
    ...['end', 'jump-end'].flatMap((position) => [createRow(`steps(1, ${position})`, 'step-end'), createRow(`steps(@integer, ${position})`, 'steps(@integer)')]),
    createRow('scale(@declaration-value, @declaration-value)', 'scale(@declaration-value)'),
    ...['0', '0px'].map((zero) => createRow(`translate(@length-percentage, ${zero})`, 'translate(@length-percentage)')),
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const functions = [
    defineRule('no-invalid-math', {
        messages: { rejected: (sum: string) => `Browsers drop "${sum}", as a number and a value with a unit have no sum. Write the unit of both` },
        check: ({ sheet, report }) =>
            expressions(sheet, [...mathFunctionNames], Value.isMath).flatMap(({ value, call }) => {
                const text = Value.text([call]);
                const { start } = Value.span(call);
                const fault = Result.try(() => calc(text, { onParseError: throwError })).pipe(Result.getFailure, Option.filter(isParseError));
                return Option.toArray(fault).map(({ sourceStart, sourceEnd }) => report('rejected', value.at({ start: start + sourceStart, end: start + sourceEnd + 1 }), text.slice(sourceStart, sourceEnd + 1)));
            }),
    }),

    defineRule('no-nested-calc', {
        fixable: true,
        messages: { rejected: (outer: string) => `Unexpected calc() inside ${outer}(). Math functions take calc sums directly` },
        check: ({ sheet, lexer, report }) =>
            expressions(sheet, [...mathFunctionNames, 'calc-size']).flatMap(({ value, call }) => Value.args(call).flatMap((nodes) => collectOperands(nodes).flatMap(({ part, rewrite }) => Option.toArray(rewrite(value, part, lexer)).map(({ message, edits }) => report(message, value.on(part, edits), call.getName()))))),
    }),

    defineRule('prefer-short-functions', {
        fixable: true,
        messages: { rejected: (name: string, equal: string) => `This ${name}() equals "${equal}"` },
        check: ({ sheet, lexer, report }) =>
            expressions(sheet, shortTemplates.callees)
                .filter(({ call }) => !Value.isCall('scale')(call) || !Value.within(call.value).some(Value.isCustomCall))
                .flatMap(({ value, call }) =>
                    Option.toArray(shortTemplates(value, call, lexer)).map(({ message, edits, text }) => {
                        const next = value.text[Value.span(call).end] ?? '';
                        const separate = !text.endsWith(')') && Value.ident(Value.parse(text + next)[0]) !== text;
                        return report(message, value.on(call, separate ? edits.map((edit) => ({ ...edit, text: `${edit.text} ` })) : edits), call.getName(), text);
                    }),
                ),
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { functions };
