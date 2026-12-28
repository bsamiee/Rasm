import { Array, BigInt, Boolean, Equal, Function, HashSet, Iterable, Match, Number, Option, Record, Result, String, Struct } from 'effect';
import { type ArithmExpr, BinAritOperator, BinTestOperator, type TestExpr, UnAritOperator, UnTestOperator, type Word } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const DIGITS = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const certainFailure: Integer = Result.fail({ certain: true });
const unknown: Integer = Result.fail({ certain: false });
const zero = Result.succeed(0n);
const equalities: Record.ReadonlyRecord<string, boolean> = { '=': true, '==': true, '!=': false };

// --- [TYPES] ---------------------------------------------------------------------------

type Integer = Result.Result<bigint, { readonly certain: boolean }>;
type Value = bigint | boolean | Integer;
type Step = readonly [scope: Scope, value: Integer];
type Operand = readonly [...Step, write?: (...step: Step) => Step];

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Result.isResult(value) ? value : Result.succeed(BigInt.BigInt.asIntN(64, BigInt.BigInt(value))));
const verdict = Option.match({ onNone: () => unknown, onSome: wrap });
const fails = (value: Integer): boolean => Result.isFailure(value) && value.failure.certain;
const blocked = ({ errors }: Scope) => errors.some(Struct.get('certain'));

// --- [OPERATORS]

const unary: Record<UnAritOperator, { readonly apply: (x: bigint) => Value; readonly stores: boolean }> = {
    [UnAritOperator.Not]: { apply: (x) => x === 0n, stores: false },
    [UnAritOperator.BitNegation]: { apply: (x) => ~x, stores: false },
    [UnAritOperator.Minus]: { apply: (x) => -x, stores: false },
    [UnAritOperator.Plus]: { apply: Function.identity, stores: false },
    [UnAritOperator.Inc]: { apply: BigInt.increment, stores: true },
    [UnAritOperator.Dec]: { apply: BigInt.decrement, stores: true },
};
const relations = [
    { spelling: '-eq', test: BinTestOperator.TsEql, operator: BinAritOperator.Eql, apply: BigInt.Equivalence },
    { spelling: '-ne', test: BinTestOperator.TsNeq, operator: BinAritOperator.Neq, apply: (x: bigint, y: bigint) => x !== y },
    { spelling: '-lt', test: BinTestOperator.TsLss, operator: BinAritOperator.Lss, apply: BigInt.isLessThan },
    { spelling: '-le', test: BinTestOperator.TsLeq, operator: BinAritOperator.Leq, apply: BigInt.isLessThanOrEqualTo },
    { spelling: '-gt', test: BinTestOperator.TsGtr, operator: BinAritOperator.Gtr, apply: BigInt.isGreaterThan },
    { spelling: '-ge', test: BinTestOperator.TsGeq, operator: BinAritOperator.Geq, apply: BigInt.isGreaterThanOrEqualTo },
];
const binary = new Map(
    Array.flatMap(
        [
            [[BinAritOperator.Add, BinAritOperator.AddAssgn], BigInt.sum],
            [[BinAritOperator.Sub, BinAritOperator.SubAssgn], BigInt.subtract],
            [[BinAritOperator.Mul, BinAritOperator.MulAssgn], BigInt.multiply],
            [[BinAritOperator.Quo, BinAritOperator.QuoAssgn], (x, y) => Option.getOrElse(BigInt.divide(x, y), () => certainFailure)],
            [[BinAritOperator.Rem, BinAritOperator.RemAssgn], (x, y) => (y === 0n ? certainFailure : x % y)],
            [
                [BinAritOperator.Pow, BinAritOperator.PowAssgn],
                (x, y, dialect) => {
                    const negative = dialect.isZsh ? unknown : certainFailure;
                    const square = (power: bigint, bit: string) => BigInt.BigInt.asIntN(64, power * power * (bit === '1' ? x : 1n));
                    return y < 0n ? negative : Iterable.reduce(y.toString(2), 1n, square);
                },
            ],
            [[BinAritOperator.Shl, BinAritOperator.ShlAssgn], (x, y) => x << (y & 63n)],
            [[BinAritOperator.Shr, BinAritOperator.ShrAssgn], (x, y) => x >> (y & 63n)],
            [[BinAritOperator.And, BinAritOperator.AndAssgn], (x, y) => x & y],
            [[BinAritOperator.Or, BinAritOperator.OrAssgn], (x, y) => x | y],
            [[BinAritOperator.Xor, BinAritOperator.XorAssgn], (x, y) => x ^ y],
            [[BinAritOperator.XorBool, BinAritOperator.XorBoolAssgn], (x, y) => (x !== 0n) !== (y !== 0n)],
            [[BinAritOperator.AndArit, BinAritOperator.AndBoolAssgn], (_, y) => y !== 0n, false],
            [[BinAritOperator.OrArit, BinAritOperator.OrBoolAssgn], (_, y) => y !== 0n, true],
            ...relations.map(({ operator, apply }) => [[operator], apply] as const),
        ],
        ([forms, apply, settles]: readonly [forms: readonly BinAritOperator[], apply: (x: bigint, y: bigint, dialect: Dialect) => Value, settles?: boolean]) => forms.map((form, place) => [form, { apply, settles, stores: place > 0 }] as const),
    ),
);

// --- [INTEGERS]

const variable = (text: string, scope: Scope, position?: Option.Option<bigint>): Parameter | undefined => {
    const { name = text, index } = /^(?<name>\w+)\[(?<index>[+\-]?(?:0|[1-9]\d*))\]$/v.exec(text)?.groups ?? {};
    const select = () => {
        const base = scope.get(name);
        const slot = index === undefined ? position : BigInt.fromString(index);
        return slot === undefined ? base : base.index(slot, scope.dialect);
    };
    return Scope.identifier.test(name) ? select() : undefined;
};
const read = (text: string, scope: Scope, position?: Option.Option<bigint>, visited = HashSet.empty<string>()): Integer => {
    const { isZsh, options } = scope.dialect;
    const resolve = (parameter: Parameter) =>
        Option.match(parameter.items, {
            onNone: () => unknown,
            onSome: (items) => {
                const invalid = HashSet.has(visited, text) || (parameter.list && !options.ksharrays && items.length > 1) || (options.nounset && items.length === 0);
                return invalid ? certainFailure : read(items[0]?.trim() ?? '', scope, undefined, HashSet.add(visited, text));
            },
        });
    const literal = () => {
        const magnitude = text.replace(/^[+\-]/v, '');
        const digits = isZsh && /^\d/v.test(magnitude) ? magnitude.replaceAll('_', '') : magnitude;
        const { radix, places = '' } = /^(?<radix>\d+)#(?<places>[\w@]+)$/v.exec(digits)?.groups ?? {};
        const signed = (value: bigint) => wrap(text.startsWith('-') ? -value : value);
        const based = (base: number) => {
            const caseless = DIGITS.indexOf('A');
            const values = Array.fromIterable(base <= caseless ? places.toLowerCase() : places).map((digit) => DIGITS.indexOf(digit));
            const valid = Number.between(base, { minimum: 2, maximum: isZsh ? caseless : DIGITS.length }) && values.every(Number.between({ minimum: 0, maximum: base - 1 }));
            const invalid = isZsh ? unknown : certainFailure;
            return valid ? signed(values.reduce((sum, value) => sum * BigInt.BigInt(base) + BigInt.BigInt(value), 0n)) : invalid;
        };
        const plain = () => {
            const value = options.octalzeroes && /^0\d+$/v.test(digits) ? `0o${digits}` : digits;
            const supported = /^(?:0x[\da-f]+|\d+)$/iv.test(digits) || (isZsh && /^0b[01]+$/iv.test(digits));
            return supported ? Option.match(BigInt.fromString(value), { onSome: signed, onNone: () => certainFailure }) : unknown;
        };
        return radix === undefined ? plain() : based(Number.Number(radix));
    };
    const empty = text === '' || (position !== undefined && !options.ksharrays && Option.contains(position, 0n));
    const selected = variable(text, scope, position);
    const decode = () => (selected === undefined ? literal() : resolve(selected));
    return empty ? zero : decode();
};

// --- [ARITHMETIC]

const subscript = ({ parts: [part, ...rest] }: Word) => (rest.length === 0 && part?.type === 'ParamExp' && part.short && part.dollar.line === 0 && part.index !== null ? part : undefined);
const operands: (node: ArithmExpr | null) => Iterable<Word> = Match.type<ArithmExpr | null>().pipe(
    Match.withReturnType<Iterable<Word>>(),
    Match.when(null, () => []),
    Match.when({ type: 'Word' }, (word) => {
        const part = subscript(word);
        return part === undefined ? [word] : operands(part.index);
    }),
    Match.when({ type: 'BinaryArithm' }, ({ x, y }) => Iterable.flatMap([x, y], operands)),
    Match.when({ type: 'CallArithm' }, ({ args }) => Iterable.flatMap(args, operands)),
    Match.orElse(({ x }) => operands(x)),
);
const choose = (scope: Scope, condition: Integer, met: () => Operand, unmet: () => Operand): Operand => {
    const join = (): Step => {
        const [yes, left] = met();
        const [no, right] = unmet();
        return [yes.join(no), Equal.equals(left, right) ? left : unknown];
    };
    return fails(condition) ? [scope, condition] : Result.match(condition, { onSuccess: (value) => (value === 0n ? unmet : met)(), onFailure: join });
};

const compute: (node: ArithmExpr | null, scope: Scope, expanded: ReadonlyMap<Word, string | undefined>, assigned?: Integer) => Operand = Match.fn((...[node]: Parameters<typeof compute>) => node).pipe(
    Match.withReturnType<Operand>(),
    Match.when(null, (_, __, scope) => [scope, zero]),
    Match.when({ type: 'BinaryArithm', op: BinAritOperator.TernQuest, y: { type: 'BinaryArithm', op: BinAritOperator.TernColon } }, ({ x, y }, _, scope, expanded) => {
        const [next, condition] = compute(x, scope, expanded);
        return choose(
            next,
            condition,
            () => compute(y.x, next, expanded),
            () => compute(y.y, next, expanded),
        );
    }),
    Match.when({ type: 'BinaryArithm', op: BinAritOperator.Assgn }, ({ x, y }, _, scope, expanded) => {
        const [next, value] = compute(y, scope, expanded);
        return fails(value) ? [next, value] : compute(x, next, expanded, value);
    }),
    Match.discriminatorsExhaustive('type')({
        Word: (word, _, scope, expanded, assigned) => {
            const part = subscript(word);
            const [next, index] = part === undefined ? [scope, zero] : compute(part.index, scope, expanded);
            const position = Result.getSuccess(index);
            const name = part?.param?.value ?? expanded.get(word);
            const quoted = word.parts.some((piece) => piece.type === 'SglQuoted' || (piece.type === 'DblQuoted' && !scope.dialect.supports('quotedArithmetic')));
            const set = (target: string, after: Scope, value: Integer): Step => {
                const { dialect } = after;
                const current = after.get(target);
                const parameter = Parameter.from(Result.getSuccess(value).pipe(Option.map(String.String)), [Origin.Arithmetic()]);
                const indexed = part !== undefined || (current.list && dialect.options.ksharrays);
                const invalid = Option.contains(after.attributes(target).readonly, true) || (part !== undefined && !dialect.options.ksharrays && Option.contains(position, 0n));
                const updated = indexed ? current.put(position, parameter, false, dialect) : parameter;
                return invalid ? [after, certainFailure] : [after.set(target, updated), value];
            };
            const write = (after: Scope, value: Integer): Step => {
                const failure = fails(value) ? certainFailure : unknown;
                return !fails(value) && name !== undefined && Scope.identifier.test(name) ? set(name, after, value) : [after, failure];
            };
            const slot = part === undefined ? undefined : position;
            const resolve = (): Operand => [next, name === undefined ? unknown : read(name, next, slot), write];
            const evaluate = (): Operand => (assigned === undefined ? resolve() : write(next, assigned));
            return quoted || fails(index) ? [next, certainFailure] : evaluate();
        },
        ParenArithm: ({ x }, _, scope, expanded) => compute(x, scope, expanded),
        UnaryArithm: ({ op, post, x }, _, scope, expanded) => {
            const [next, value, write] = compute(x, scope, expanded);
            const { apply, stores } = unary[op];
            const result = Result.flatMap(value, (operand) => wrap(apply(operand)));
            const [after, stored] = stores && write !== undefined ? write(next, result) : [next, result];
            return [after, post && !fails(stored) ? value : stored];
        },
        BinaryArithm: ({ op, x, y }, _, scope, expanded) => {
            const { apply = () => unknown, settles, stores = false } = binary.get(op) ?? {};
            const reverse = scope.dialect.isZsh && x?.type === 'Word' && settles === undefined;
            const [next, first, write] = compute(reverse ? y : x, scope, expanded);
            const finish = (after: Scope, value: Integer, save: Operand[2]): Step => (stores && save !== undefined ? save(after, value) : [after, value]);
            const both = (): Step => {
                const [after, second, other] = compute(reverse ? x : y, next, expanded);
                const [left, right] = reverse ? [second, first] : [first, second];
                const required = settles === undefined ? left : zero;
                const result = op === BinAritOperator.Comma ? right : Result.all([required, right]).pipe(Result.flatMap(([a, b]) => wrap(apply(a, b, scope.dialect))));
                return fails(second) ? [after, second] : finish(after, result, reverse ? other : write);
            };
            const skip = () => finish(next, wrap(settles === true), write);
            const branch = (stop: boolean) => choose(next, first, stop ? skip : both, stop ? both : skip);
            const resume = () => (settles === undefined ? both() : branch(settles));
            return fails(first) ? [next, first] : resume();
        },
        CallArithm: (_, __, scope) => [scope, unknown],
        FlagsArithm: ({ x }, _, scope, expanded) => [compute(x, scope, expanded)[0], unknown],
    }),
);

// --- [CONDITIONS]

const conditions: readonly { readonly spelling: string; readonly test: UnTestOperator; readonly holds: (text: string, scope: Scope) => Option.Option<boolean> }[] = [
    { spelling: '-z', test: UnTestOperator.TsEmpStr, holds: (text) => Option.some(text === '') },
    { spelling: '-n', test: UnTestOperator.TsNempStr, holds: (text) => Option.some(text !== '') },
    { spelling: '-v', test: UnTestOperator.TsVarSet, holds: (name, scope) => Option.map(variable(name, scope)?.items ?? Option.none(), Array.isReadonlyArrayNonEmpty) },
    { spelling: '-o', test: UnTestOperator.TsOptSet, holds: (name, { dialect }) => Option.fromUndefinedOr(dialect.settings.get(name)) },
];
const testWords = (words: readonly string[], scope: Scope): Option.Option<boolean> => {
    const [first = '', second = '', third = ''] = words;
    const condition = Array.findFirst(conditions, ({ spelling }) => spelling === first);
    const relation = Array.findFirst(relations, ({ spelling }) => spelling === second);
    const decimal = (text: string) => BigInt.fromString(text).pipe(Option.filter((value) => /^[+\-]?\d+$/v.test(text.trim()) && BigInt.BigInt.asIntN(64, value) === value));
    const related = () => Option.all([relation, decimal(first), decimal(third)]).pipe(Option.map(([{ apply }, left, right]) => apply(left, right)));
    const forms = [
        () => Option.some(false),
        () => Option.some(first !== ''),
        () => Option.flatMap(condition, ({ holds }) => holds(second, scope)),
        () =>
            Record.get(equalities, second).pipe(
                Option.map((equal) => (first === third) === equal),
                Option.orElse(related),
            ),
    ];
    return Option.orElse(forms[words.length]?.() ?? Option.none(), () => (first === '!' ? Option.map(testWords(words.slice(1), scope), Boolean.not) : Option.none()));
};

const calculate: (
    node: ArithmExpr | Exclude<TestExpr, { readonly type: 'ParenTest' }> | readonly string[] | null,
    scope: Scope,
    reader: { readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>]; readonly matches: (pattern: Word, text: Option.Option<string>, scope: Scope) => readonly [Scope, Option.Option<boolean>] },
) => Step = Match.fn((...[node]: Parameters<typeof calculate>) => node).pipe(
    Match.withReturnType<Step>(),
    Match.when(null, (_, __, scope) => [scope, zero]),
    Match.when({ type: 'UnaryTest', x: { type: 'Word' } }, ({ op, x }, _, scope, reader) => {
        const [next, text] = reader.text(x, scope);
        const condition = Array.findFirst(conditions, ({ test }) => test === op);
        return [
            next,
            Option.all([condition, text]).pipe(
                Option.flatMap(([{ holds }, operand]) => holds(operand, next)),
                verdict,
            ),
        ];
    }),
    Match.when({ type: 'BinaryTest', x: { type: 'Word' }, y: { type: 'Word' } }, ({ op, x, y }, _, scope, reader) => {
        const [next, text] = reader.text(x, scope);
        const isPattern = op === BinTestOperator.TsMatch || op === BinTestOperator.TsMatchShort || op === BinTestOperator.TsNoMatch;
        const match = (): Step => {
            const [after, matched] = reader.matches(y, text, next);
            return [after, verdict(op === BinTestOperator.TsNoMatch ? Option.map(matched, Boolean.not) : matched)];
        };
        const compare = (): Step => {
            const [after, other] = reader.text(y, next);
            const relation = Array.findFirst(relations, ({ test }) => test === op);
            const values = Option.all([relation, text, other]);
            const result = Option.match(values, {
                onNone: () => unknown,
                onSome: ([{ apply }, left, right]) =>
                    Result.gen(function* () {
                        return BigInt.BigInt(apply(yield* read(left.trim(), after), yield* read(right.trim(), after)));
                    }),
            });
            return [after, result];
        };
        const evaluate = isPattern ? match : compare;
        return blocked(next) ? [next, certainFailure] : evaluate();
    }),
    Match.when({ type: Match.is('BinaryTest', 'UnaryTest') }, (_, __, scope) => [scope, unknown]),
    Match.when({ type: Match.string }, (expression, _, scope, reader) => {
        const [next, entries] = Array.mapAccum(operands(expression), scope, (current, word) => {
            const [updated, text] = blocked(current) ? [current, Option.none<string>()] : reader.text(word, current);
            return [updated, [word, Option.getOrUndefined(text)?.trim()] as const];
        });
        const [after, result] = blocked(next) ? [next, certainFailure] : compute(expression, next, new Map(entries));
        return [after, result];
    }),
    Match.orElse((words, _, scope) => [scope, verdict(testWords(words, scope))]),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { calculate };
