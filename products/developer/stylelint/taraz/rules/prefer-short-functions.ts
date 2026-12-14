import { Array } from 'effect';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const row = (find: string, replace: string) => ({ message: 'rejected', find, replace }) as const;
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

const preferShortFunctions = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejected: (name: string, equal: string) => `This ${name}() equals "${equal}"`,
    },
    options: {},
    check: ({ sheet, lexer, found }) => sheet.calls(...short.callees).flatMap(({ value, call }) => Array.fromOption(short(value, call, lexer)).map(({ message, edits, text }) => found(message, value.at(Value.span(call), edits), call.getName(), text))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferShortFunctions };
