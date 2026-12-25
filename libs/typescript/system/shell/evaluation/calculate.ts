import { Array, Boolean, Function, HashSet, Match, Number, Option, type Predicate, Record, Result, String } from 'effect';
import { type ArithmExpr, BinAritOperator, BinTestOperator, type TestExpr, UnAritOperator, UnTestOperator, type Word } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const DIGITS = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const caseless = DIGITS.indexOf('A');
const certainFailure: Integer = Result.fail({ certain: true });
const unknown: Integer = Result.fail({ certain: false });

// --- [TYPES] ---------------------------------------------------------------------------

type Integer = Result.Result<bigint, { readonly certain: boolean }>;
type Value = bigint | boolean | Integer;
type Step = readonly [Scope, Integer];
type Reader = { readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>]; readonly matches: (pattern: Word, text: string, scope: Scope) => Option.Option<boolean> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Result.isResult(value) ? value : Result.succeed(BigInt.asIntN(64, BigInt(value))));
const lift = (operands: readonly Integer[], apply: (...values: readonly bigint[]) => Value): Integer => Result.flatMap(Result.all(operands), (values) => wrap(apply(...values)));
const exceed = ({ isZsh }: Dialect) => (isZsh ? unknown : certainFailure);
const verdict = Option.match({ onNone: () => unknown, onSome: (holds: boolean) => wrap(holds) });

// --- [OPERATORS]

const unary: Record<UnAritOperator, { readonly apply: (x: bigint) => Value; readonly stores: boolean }> = {
    [UnAritOperator.Not]: { apply: (x) => x === 0n, stores: false },
    [UnAritOperator.BitNegation]: { apply: (x) => ~x, stores: false },
    [UnAritOperator.Minus]: { apply: (x) => -x, stores: false },
    [UnAritOperator.Plus]: { apply: Function.identity, stores: false },
    [UnAritOperator.Inc]: { apply: (x) => x + 1n, stores: true },
    [UnAritOperator.Dec]: { apply: (x) => x - 1n, stores: true },
};
const binary = new Map(
    Array.flatMap(
        [
            [[BinAritOperator.Add, BinAritOperator.AddAssgn], (x, y) => x + y],
            [[BinAritOperator.Sub, BinAritOperator.SubAssgn], (x, y) => x - y],
            [[BinAritOperator.Mul, BinAritOperator.MulAssgn], (x, y) => x * y],
            [[BinAritOperator.Quo, BinAritOperator.QuoAssgn], (x, y) => (y === 0n ? certainFailure : x / y)],
            [[BinAritOperator.Rem, BinAritOperator.RemAssgn], (x, y) => (y === 0n ? certainFailure : x % y)],
            [[BinAritOperator.Pow, BinAritOperator.PowAssgn], (x, y, dialect) => (y < 0n ? exceed(dialect) : [...y.toString(2)].reduce((power, bit) => BigInt.asIntN(64, power * power * x ** BigInt(bit)), 1n))],
            [[BinAritOperator.Shl, BinAritOperator.ShlAssgn], (x, y) => x << (y & 63n)],
            [[BinAritOperator.Shr, BinAritOperator.ShrAssgn], (x, y) => x >> (y & 63n)],
            [[BinAritOperator.And, BinAritOperator.AndAssgn], (x, y) => x & y],
            [[BinAritOperator.Or, BinAritOperator.OrAssgn], (x, y) => x | y],
            [[BinAritOperator.Xor, BinAritOperator.XorAssgn], (x, y) => x ^ y],
            [[BinAritOperator.XorBool, BinAritOperator.XorBoolAssgn], (x, y) => (x !== 0n) !== (y !== 0n)],
            [[BinAritOperator.AndArit, BinAritOperator.AndBoolAssgn], (_, y) => y !== 0n, (x) => x === 0n],
            [[BinAritOperator.OrArit, BinAritOperator.OrBoolAssgn], (_, y) => y !== 0n, (x) => x !== 0n],
            [[BinAritOperator.Comma, BinAritOperator.Assgn], (_, y) => y],
            [[BinAritOperator.Eql], (x, y) => x === y],
            [[BinAritOperator.Neq], (x, y) => x !== y],
            [[BinAritOperator.Lss], (x, y) => x < y],
            [[BinAritOperator.Gtr], (x, y) => x > y],
            [[BinAritOperator.Leq], (x, y) => x <= y],
            [[BinAritOperator.Geq], (x, y) => x >= y],
        ],
        ([forms, apply, settles]: readonly [forms: readonly [plain: BinAritOperator, assigning?: BinAritOperator], apply: (x: bigint, y: bigint, dialect: Dialect) => Value, settles?: Predicate.Predicate<bigint>]) => forms.map((form, place) => [form, { apply, settles, stores: place > 0 }] as const),
    ),
);
const relations = [
    { spelling: '-eq', test: BinTestOperator.TsEql, operator: BinAritOperator.Eql },
    { spelling: '-ne', test: BinTestOperator.TsNeq, operator: BinAritOperator.Neq },
    { spelling: '-lt', test: BinTestOperator.TsLss, operator: BinAritOperator.Lss },
    { spelling: '-le', test: BinTestOperator.TsLeq, operator: BinAritOperator.Leq },
    { spelling: '-gt', test: BinTestOperator.TsGtr, operator: BinAritOperator.Gtr },
    { spelling: '-ge', test: BinTestOperator.TsGeq, operator: BinAritOperator.Geq },
] as const;
const conditions: readonly { readonly spelling: string; readonly test: UnTestOperator; readonly holds: (text: string, scope: Scope) => Option.Option<boolean> }[] = [
    { spelling: '-z', test: UnTestOperator.TsEmpStr, holds: (text) => Option.some(text === '') },
    { spelling: '-n', test: UnTestOperator.TsNempStr, holds: (text) => Option.some(text !== '') },
    { spelling: '-v', test: UnTestOperator.TsVarSet, holds: (name, scope) => (Scope.identifier.test(name) ? Option.map(scope.get(name).first().items, Array.isReadonlyArrayNonEmpty) : Option.none()) },
    { spelling: '-o', test: UnTestOperator.TsOptSet, holds: (name, { dialect }) => Option.fromUndefinedOr(dialect.settings.get(name)) },
];
const equalities: Record.ReadonlyRecord<string, boolean> = { '=': true, '==': true, '!=': false };

// --- [READING]

const notations: readonly { readonly form: RegExp; readonly decode: (digits: string, dialect: Dialect, groups: Partial<NonNullable<RegExpExecArray['groups']>>) => Value }[] = [
    { form: /^(?:0x[\da-f]+|0|[1-9]\d*)?$/iv, decode: BigInt },
    { form: /^0b[01]+$/iv, decode: (digits, { isZsh }) => (isZsh ? BigInt(digits) : unknown) },
    { form: /^0\d+$/v, decode: (digits, { options }) => Option.getOrElse(Option.liftThrowable(BigInt)(`${options.octalzeroes ? '0o' : ''}${digits}`), () => certainFailure) },
    {
        form: /^(?<radix>\d+)#(?<places>[\w@]+)$/v,
        decode: (_, dialect, { radix = '', places = '' }) => {
            const base = Number.Number(radix);
            const values = Array.fromIterable(base <= caseless ? places.toLowerCase() : places).map((digit) => DIGITS.indexOf(digit));
            return Number.between(base, { minimum: 2, maximum: dialect.isZsh ? caseless : DIGITS.length }) && values.every((value) => value !== -1 && value < base) ? values.reduce((sum, value) => sum * BigInt(base) + BigInt(value), 0n) : exceed(dialect);
        },
    },
];
const read = (text: string, scope: Scope, visited = HashSet.empty<string>()): Integer => {
    const { dialect } = scope;
    const magnitude = text.replace(/^[+\-]/v, '');
    const number = Array.findFirst(notations, ({ form, decode }) => Option.map(Option.fromNullOr(form.exec(magnitude)), ({ groups = {} }) => decode(magnitude, dialect, groups)));
    const { items, list } = scope.get(text);
    const variable = Option.match(items, { onNone: () => unknown, onSome: ([value = '']) => (HashSet.has(visited, text) || (list && dialect.isZsh) ? certainFailure : read(value.trim(), scope, HashSet.add(visited, text))) });
    return Scope.identifier.test(text) ? variable : lift([wrap(Option.getOrElse(number, () => unknown))], (value = 0n) => (text.startsWith('-') ? -value : value));
};

// --- [ARITHMETIC]

const store = (target: ArithmExpr | null, scope: Scope, value: Integer): Scope => {
    const [part, ...others] = target?.type === 'Word' ? target.parts : [];
    const nameNode = part?.type === 'ParamExp' ? part.param : part;
    const name = nameNode?.type === 'Lit' ? nameNode.value : '';
    const text = Option.map(Result.getSuccess(value), (integer) => `${integer}`);
    const parameter = part?.type === 'ParamExp' ? scope.get(name).toUnknown({ list: true }) : Parameter.from(text, [Origin.Arithmetic()]);
    return others.length === 0 && Scope.identifier.test(name) ? scope.set(name, parameter) : scope;
};
const combine = (operator: BinAritOperator, [scope, left]: Step, evaluate: (scope: Scope) => Step): Step => {
    const { apply = () => unknown, settles } = binary.get(operator) ?? {};
    const [after, right] = evaluate(scope);
    const both: Step = [after, lift([left, right], (x = 0n, y = 0n) => apply(x, y, scope.dialect))];
    const shortCircuit = (settle: Predicate.Predicate<bigint>) =>
        Result.match(left, { onFailure: ({ certain }): Step => (certain ? [scope, left] : [scope.join(after), Result.isSuccess(right) && settle(right.success) ? wrap(right.success !== 0n) : unknown]), onSuccess: (value): Step => (settle(value) ? [scope, wrap(value !== 0n)] : both) });
    return settles === undefined ? both : shortCircuit(settles);
};
const compute = (expression: ArithmExpr | null, scope: Scope, reader: Reader): Step =>
    expression === null
        ? [scope, wrap(0n)]
        : Match.value(expression).pipe(
              Match.withReturnType<Step>(),
              Match.when({ type: 'BinaryArithm', op: BinAritOperator.TernQuest, y: { type: 'BinaryArithm', op: BinAritOperator.TernColon } }, ({ x, y }) => {
                  const [after, condition] = compute(x, scope, reader);
                  const met = compute(y.x, after, reader);
                  const unmet = compute(y.y, after, reader);
                  return Result.match(condition, { onFailure: () => [met[0].join(unmet[0]), condition], onSuccess: (value) => (value === 0n ? unmet : met) });
              }),
              Match.discriminatorsExhaustive('type')({
                  Word: (word) => {
                      const [next, text] = reader.text(word, scope);
                      const isQuoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !scope.dialect.supports('quotedArithmetic')));
                      const source = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
                      return [next, isQuoted ? certainFailure : Option.match(source, { onNone: () => unknown, onSome: (raw) => read(raw, next) })];
                  },
                  ParenArithm: ({ x }) => compute(x, scope, reader),
                  UnaryArithm: ({ op, post, x }) => {
                      const [next, value] = compute(x, scope, reader);
                      const { apply, stores } = unary[op];
                      const result = lift([value], (operand = 0n) => apply(operand));
                      return [stores ? store(x, next, result) : next, post ? value : result];
                  },
                  BinaryArithm: ({ op, x, y }) => {
                      const [after, result] = combine(op, compute(op === BinAritOperator.Assgn ? null : x, scope, reader), (from) => compute(y, from, reader));
                      return [binary.get(op)?.stores === true ? store(x, after, result) : after, result];
                  },
                  CallArithm: () => [scope, unknown],
                  FlagsArithm: () => [scope, unknown],
              }),
          );

// --- [TESTS]

const match = ({ op, x, y }: Extract<TestExpr, { readonly type: 'BinaryTest' }>, scope: Scope, reader: Reader): Step => {
    const [next, text] = x?.type === 'Word' ? reader.text(x, scope) : [scope, Option.none()];
    const matched = Option.flatMap(text, (subject) => (y?.type === 'Word' ? reader.matches(y, subject, next) : Option.none()));
    return [next, verdict(op === BinTestOperator.TsNoMatch ? Option.map(matched, Boolean.not) : matched)];
};
const testWords = (words: readonly string[], scope: Scope): Option.Option<boolean> => {
    const [first = '', second = '', third = ''] = words;
    const condition = Array.findFirst(conditions, ({ spelling }) => spelling === first);
    const relation = Array.findFirst(relations, ({ spelling }) => spelling === second && /^-?\d{1,18} -?\d{1,18}$/v.test(`${first} ${third}`));
    const related = Option.map(relation, ({ operator }) => Result.getOrElse(combine(operator, [scope, wrap(BigInt(first))], () => [scope, wrap(BigInt(third))])[1], () => 0n) === 1n);
    const forms = [
        Option.some(false),
        Option.some(first !== ''),
        Option.flatMap(condition, ({ holds }) => holds(second, scope)),
        Option.orElse(
            Option.map(Record.get(equalities, second), (equal) => (first === third) === equal),
            () => related,
        ),
    ];
    return Option.orElse(forms[words.length] ?? Option.none(), () => (first === '!' ? Option.map(testWords(words.slice(1), scope), Boolean.not) : Option.none()));
};

const calculate = (node: ArithmExpr | Exclude<TestExpr, { readonly type: 'ParenTest' }> | readonly string[] | null, scope: Scope, reader: Reader): Step =>
    Match.value(node).pipe(
        Match.withReturnType<Step>(),
        Match.when(Match.null, () => [scope, wrap(0n)]),
        Match.when({ type: 'UnaryTest', x: { type: 'Word' } }, ({ op, x }) => {
            const [next, text] = reader.text(x, scope);
            const condition = Array.findFirst(conditions, ({ test }) => test === op);
            return [next, verdict(Option.flatMap(Option.all([condition, text]), ([{ holds }, operand]) => holds(operand, next)))];
        }),
        Match.when({ type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort, BinTestOperator.TsNoMatch) }, (test) => match(test, scope, reader)),
        Match.when({ type: 'BinaryTest', x: { type: 'Word' }, y: { type: 'Word' } }, ({ op, x, y }) =>
            Option.match(
                Array.findFirst(relations, ({ test }) => test === op),
                { onNone: () => [scope, unknown], onSome: ({ operator }) => combine(operator, compute(x, scope, reader), (from) => compute(y, from, reader)) },
            ),
        ),
        Match.when({ type: Match.is('BinaryTest', 'UnaryTest') }, () => [scope, unknown]),
        Match.when({ type: Match.string }, (expression) => compute(expression, scope, reader)),
        Match.orElse((words) => [scope, verdict(testWords(words, scope))]),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { calculate };
