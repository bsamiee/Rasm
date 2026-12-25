import { Array, Function, HashSet, Match, Number, Option, type Predicate, Result, String, UndefinedOr } from 'effect';
import { type ArithmExpr, BinAritOperator, UnAritOperator, type Word } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const DIGITS = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const caseless = DIGITS.indexOf('A');
const failed: Integer = Result.failVoid;
const unknown: Integer = Result.succeedNone;

// --- [TYPES] ---------------------------------------------------------------------------

type Integer = Result.Result<Option.Option<bigint>, void>;
type Value = bigint | boolean | Integer;

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Result.isResult(value) ? value : Result.succeedSome(BigInt.asIntN(64, BigInt(value))));
const lift = (operands: readonly Integer[], apply: (...known: readonly bigint[]) => Value): Integer => Result.flatMap(Result.all(operands), (held) => Option.match(Option.all(held), { onNone: () => unknown, onSome: (known) => wrap(apply(...known)) }));
const exceed = ({ isZsh }: Dialect) => (isZsh ? unknown : failed);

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
            [[BinAritOperator.Quo, BinAritOperator.QuoAssgn], (x, y) => (y === 0n ? failed : x / y)],
            [[BinAritOperator.Rem, BinAritOperator.RemAssgn], (x, y) => (y === 0n ? failed : x % y)],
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

// --- [READING]

const notations: readonly { readonly form: RegExp; readonly decode: (written: string, dialect: Dialect, groups: Partial<NonNullable<RegExpExecArray['groups']>>) => Value }[] = [
    { form: /^(?:0x[\da-f]+|0|[1-9]\d*)?$/iv, decode: BigInt },
    { form: /^0b[01]+$/iv, decode: (written, { isZsh }) => (isZsh ? BigInt(written) : unknown) },
    { form: /^0\d+$/v, decode: (written, { options }) => Option.getOrElse(Option.liftThrowable(BigInt)(`${options.octalzeroes ? '0o' : ''}${written}`), () => failed) },
    {
        form: /^(?<radix>\d+)#(?<places>[\w@]+)$/v,
        decode: (_, dialect, { radix = '', places = '' }) => {
            const base = Number.Number(radix);
            const values = Array.fromIterable(base <= caseless ? places.toLowerCase() : places).map((digit) => DIGITS.indexOf(digit));
            return Number.between(base, { minimum: 2, maximum: dialect.isZsh ? caseless : DIGITS.length }) && values.every((value) => value !== -1 && value < base) ? values.reduce((sum, value) => sum * BigInt(base) + BigInt(value), 0n) : exceed(dialect);
        },
    },
];
const read = (text: string, scope: Scope, dialect: Dialect, visited: HashSet.HashSet<string> = HashSet.empty()): Integer => {
    const magnitude = text.replace(/^[+\-]/v, '');
    const number = Array.findFirst(notations, ({ form, decode }) => Option.map(Option.fromNullOr(form.exec(magnitude)), ({ groups = {} }) => decode(magnitude, dialect, groups)));
    const { items, list } = scope.get(text);
    return Scope.identifier.test(text)
        ? Option.match(items, { onNone: () => unknown, onSome: ([held = '']) => (HashSet.has(visited, text) || (list && dialect.isZsh) ? failed : read(held.trim(), scope, dialect, HashSet.add(visited, text))) })
        : lift(
              [
                  number.pipe(
                      Option.getOrElse(() => unknown),
                      wrap,
                  ),
              ],
              (value = 0n) => (text.startsWith('-') ? -value : value),
          );
};

// --- [EVALUATION]

const store = <S extends { readonly scope: Scope }>(target: ArithmExpr | null, state: S, value: Integer): S => {
    const [part, ...others] = target?.type === 'Word' ? target.parts : [];
    const held = value.pipe(
        Result.getSuccess,
        Option.flatten,
        Option.map((known) => `${known}`),
    );
    const named = part?.type === 'ParamExp' ? part.param : part;
    const name = named?.type === 'Lit' ? named.value : '';
    const written = part?.type === 'ParamExp' ? state.scope.get(name).toUnknown({ list: true }) : Parameter.from(held, [Origin.Arithmetic()]);
    return others.length === 0 && Scope.identifier.test(name) ? { ...state, scope: state.scope.set(name, written) } : state;
};
const calculate = <S extends { readonly scope: Scope }>(expression: ArithmExpr | null, state: S, at: { readonly dialect: Dialect; readonly text: (word: Word, state: S) => readonly [S, Option.Option<string>] }): readonly [S, Integer] => {
    type Step = readonly [S, Integer];
    const choose = ([after, left]: Step, branches: readonly (ArithmExpr | null)[], taken: (value: bigint) => Step): Step =>
        Result.match(left, { onFailure: () => [after, failed], onSuccess: Option.match({ onNone: () => [{ ...after, scope: branches.reduce((held, branch) => held.join(calculate(branch, after, at)[0].scope), after.scope) }, unknown], onSome: taken }) });
    return expression === null
        ? [state, wrap(0n)]
        : Match.value(expression).pipe(
              Match.withReturnType<Step>(),
              Match.when({ type: 'BinaryArithm', op: BinAritOperator.TernQuest, y: { type: 'BinaryArithm', op: BinAritOperator.TernColon } }, ({ x, y }) => {
                  const head = calculate(x, state, at);
                  return choose(head, [y.x, y.y], (value) => calculate(value === 0n ? y.y : y.x, head[0], at));
              }),
              Match.discriminatorsExhaustive('type')({
                  Word: (word) => {
                      const [next, text] = at.text(word, state);
                      const isQuoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !at.dialect.supports('quotedArithmetic')));
                      const written = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
                      return [next, isQuoted ? failed : Option.match(written, { onNone: () => unknown, onSome: (raw) => read(raw, next.scope, at.dialect) })];
                  },
                  ParenArithm: ({ x }) => calculate(x, state, at),
                  UnaryArithm: ({ op, post, x }) => {
                      const [next, value] = calculate(x, state, at);
                      const { apply, stores } = unary[op];
                      const result = lift([value], (known = 0n) => apply(known));
                      return [stores ? store(x, next, result) : next, post ? value : result];
                  },
                  BinaryArithm: (node) => {
                      const head = calculate(node.op === BinAritOperator.Assgn ? null : node.x, state, at);
                      return UndefinedOr.match(binary.get(node.op), {
                          onUndefined: () => [head[0], unknown],
                          onDefined: ({ apply, settles, stores }) => {
                              const both = (): Step => {
                                  const [end, right] = calculate(node.y, head[0], at);
                                  return [end, lift([head[1], right], (x = 0n, y = 0n) => apply(x, y, at.dialect))];
                              };
                              const [after, result] = settles === undefined ? both() : choose(head, [node.y], (value) => (settles(value) ? [head[0], wrap(value !== 0n)] : both()));
                              return [stores ? store(node.x, after, result) : after, result];
                          },
                      });
                  },
                  CallArithm: () => [state, unknown],
                  FlagsArithm: () => [state, unknown],
              }),
          );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { calculate };
