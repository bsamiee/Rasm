import { Array, Match, Number, Option, Record, String, Struct } from 'effect';
import { BinTestOperator, type TestExpr, UnTestOperator } from 'sh-syntax';
import type { Context } from '#/analysis/context';
import type { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const relations: readonly { readonly spelled: string; readonly op: BinTestOperator; readonly signs: readonly number[] }[] = [
    { spelled: '-eq', op: BinTestOperator.TsEql, signs: [0] },
    { spelled: '-ne', op: BinTestOperator.TsNeq, signs: [-1, 1] },
    { spelled: '-lt', op: BinTestOperator.TsLss, signs: [-1] },
    { spelled: '-le', op: BinTestOperator.TsLeq, signs: [-1, 0] },
    { spelled: '-gt', op: BinTestOperator.TsGtr, signs: [1] },
    { spelled: '-ge', op: BinTestOperator.TsGeq, signs: [0, 1] },
];
const equalities: Record.ReadonlyRecord<string, boolean> = { '=': true, '==': true, '!=': false };

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluateWords = ([first, second, third, ...others]: readonly string[]): Option.Option<boolean> => {
    const related = () =>
        /^-?\d{1,15} -?\d{1,15}$/v.test(`${first} ${third}`)
            ? Option.map(
                  Array.findFirst(relations, ({ spelled }) => spelled === second),
                  ({ signs }) => signs.includes(Math.sign(Number.Number(first) - Number.Number(third))),
              )
            : Option.none();
    const compared = () =>
        Record.get(equalities, second ?? '').pipe(
            Option.map((equal) => (first === third) === equal),
            Option.orElse(related),
        );
    return Match.value([first, second, third, others.length]).pipe(
        Match.withReturnType<Option.Option<boolean>>(),
        Match.when([Match.any, undefined, undefined, 0], () => Option.some(first !== undefined && first !== '')),
        Match.when([Match.is('-z', '-n'), Match.string, undefined, 0], () => Option.some((second === '') === (first === '-z'))),
        Match.when([Match.string, Match.string, Match.string, 0], compared),
        Match.orElse(() => Option.none()),
    );
};
const evaluateExpression = (test: TestExpr | null, scope: Scope, context: Context): Option.Option<boolean> => {
    const textOf = (side: TestExpr | null) => (side?.type === 'Word' ? Option.flatMap(Option.fromUndefinedOr(context.expand([side], scope)[1][0]), Struct.get('text')) : Option.none());
    const matched = ({ x, y }: Extract<TestExpr, { readonly type: 'BinaryTest' }>) => {
        const [pattern] = y?.type === 'Word' ? context.expand([y], scope)[1] : [];
        return Option.flatMap(textOf(x), (text) => pattern?.matches(text) ?? Option.none());
    };
    const both = (node: Extract<TestExpr, { readonly type: 'BinaryTest' }>, settles: boolean) => {
        const sides = [evaluateExpression(node.x, scope, context), evaluateExpression(node.y, scope, context)];
        return sides.some(Option.contains(settles)) ? Option.some(settles) : Option.map(Option.all(sides), () => !settles);
    };
    const related = ({ op, x, y }: Extract<TestExpr, { readonly type: 'BinaryTest' }>) => {
        const values = Option.all([x, y].map((side) => (side?.type === 'Word' ? context.calculate(side, scope)[1] : Option.none())));
        const relation = Array.findFirst(relations, (held) => held.op === op);
        return Option.zipWith(relation, values, ({ signs }, [left = 0n, right = 0n]) => signs.includes(Math.sign(Number.Number(left - right))));
    };
    return Match.value(test).pipe(
        Match.withReturnType<Option.Option<boolean>>(),
        Match.when({ type: 'Word' }, (word) => Option.map(textOf(word), String.isNonEmpty)),
        Match.when({ type: 'ParenTest' }, ({ x }) => evaluateExpression(x, scope, context)),
        Match.when({ type: 'UnaryTest', op: UnTestOperator.TsNot }, ({ x }) => Option.map(evaluateExpression(x, scope, context), (held) => !held)),
        Match.when({ type: 'UnaryTest', op: UnTestOperator.TsEmpStr }, ({ x }) => Option.map(textOf(x), String.isEmpty)),
        Match.when({ type: 'UnaryTest', op: UnTestOperator.TsNempStr }, ({ x }) => Option.map(textOf(x), String.isNonEmpty)),
        Match.when({ type: 'BinaryTest', op: BinTestOperator.AndTest }, (node) => both(node, false)),
        Match.when({ type: 'BinaryTest', op: BinTestOperator.OrTest }, (node) => both(node, true)),
        Match.when({ type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort) }, matched),
        Match.when({ type: 'BinaryTest', op: BinTestOperator.TsNoMatch }, (node) => Option.map(matched(node), (held) => !held)),
        Match.when({ type: 'BinaryTest' }, related),
        Match.orElse(() => Option.none()),
    );
};
const evaluateTest = (test: TestExpr | readonly string[] | null, scope: Scope, context: Context): Option.Option<boolean> => (test === null || 'type' in test ? evaluateExpression(test, scope, context) : evaluateWords(test));

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluateTest };
