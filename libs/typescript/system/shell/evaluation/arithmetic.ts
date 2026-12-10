import { Array, Data, Function, HashMap, HashSet, Match, Number, Option, Predicate, String, Struct, UndefinedOr } from 'effect';
import { type ArithmExpr, BinAritOperator, UnAritOperator, type Word } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome = readonly [Scope, Integer];
type Value = bigint | boolean | Integer;

// --- [CONSTANTS] -----------------------------------------------------------------------

const bits = 64;
const digits = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const arithmetic = Binding.Unknown({ origins: HashSet.make(Origin.Arithmetic()) });

// --- [MODELS] --------------------------------------------------------------------------

type Integer = Data.TaggedEnum<{ Known: { readonly value: bigint }; Unknown: object; Refused: object }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Predicate.isObject(value) ? value : Integer.Known({ value: BigInt.asIntN(bits, BigInt(value)) }));
const exceed = ({ zsh }: Dialect) => (zsh ? Integer.Unknown() : Integer.Refused());
const unary: Record<UnAritOperator, (x: bigint) => Value> = {
    [UnAritOperator.Not]: (x) => x === 0n,
    [UnAritOperator.BitNegation]: (x) => ~x,
    [UnAritOperator.Minus]: (x) => -x,
    [UnAritOperator.Plus]: Function.identity,
    [UnAritOperator.Inc]: (x) => x + 1n,
    [UnAritOperator.Dec]: (x) => x - 1n,
};
const operators = new Map(
    Array.flatMap(
        [
            [[BinAritOperator.Add, BinAritOperator.AddAssgn], (x, y) => x + y],
            [[BinAritOperator.Sub, BinAritOperator.SubAssgn], (x, y) => x - y],
            [[BinAritOperator.Mul, BinAritOperator.MulAssgn], (x, y) => x * y],
            [[BinAritOperator.Quo, BinAritOperator.QuoAssgn], (x, y) => (y === 0n ? Integer.Refused() : x / y)],
            [[BinAritOperator.Rem, BinAritOperator.RemAssgn], (x, y) => (y === 0n ? Integer.Refused() : x % y)],
            [[BinAritOperator.Pow, BinAritOperator.PowAssgn], (x, y, dialect) => (y < 0n ? exceed(dialect) : [...y.toString(2)].reduce((power, bit) => BigInt.asIntN(bits, power * power * x ** BigInt(bit)), 1n))],
            [[BinAritOperator.Shl, BinAritOperator.ShlAssgn], (x, y) => x << (y & BigInt(bits - 1))],
            [[BinAritOperator.Shr, BinAritOperator.ShrAssgn], (x, y) => x >> (y & BigInt(bits - 1))],
            [[BinAritOperator.And, BinAritOperator.AndAssgn], (x, y) => x & y],
            [[BinAritOperator.Or, BinAritOperator.OrAssgn], (x, y) => x | y],
            [[BinAritOperator.Xor, BinAritOperator.XorAssgn], (x, y) => x ^ y],
            [[BinAritOperator.XorBool, BinAritOperator.XorBoolAssgn], (x, y) => (x !== 0n) !== (y !== 0n)],
            [[BinAritOperator.AndArit, BinAritOperator.AndBoolAssgn], (x, y) => x !== 0n && y !== 0n, (x) => x === 0n],
            [[BinAritOperator.OrArit, BinAritOperator.OrBoolAssgn], (x, y) => x !== 0n || y !== 0n, (x) => x !== 0n],
            [[BinAritOperator.Comma, BinAritOperator.Assgn], (_, y) => y, Function.constFalse],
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

const lift = (values: readonly Integer[], apply: (...operands: readonly bigint[]) => Value): Integer =>
    Match.value(values).pipe(
        Match.when(Array.some(Integer.$is('Refused')), () => Integer.Refused()),
        Match.when(Array.every(Integer.$is('Known')), (known) => wrap(apply(...known.map(Struct.get('value'))))),
        Match.orElse(() => Integer.Unknown()),
    );
const read = (text: string, { scope, dialect, visited = HashSet.empty() }: { readonly scope: Scope; readonly dialect: Dialect; readonly visited?: HashSet.HashSet<string> }): Integer => {
    const follow = (value: string) => (HashSet.has(visited, text) ? Integer.Refused() : read(value.trim(), { scope, dialect, visited: HashSet.add(visited, text) }));
    return Match.value(text).pipe(
        Match.when('', () => wrap(0n)),
        Match.when(
            (held) => Scope.identifier.test(held),
            (held) =>
                Binding.$match(scope.get(held), {
                    Unset: () => wrap(0n),
                    Unknown: () => Integer.Unknown(),
                    Known: ({ value }) => follow(value),
                    Listed: ({ items }) => (dialect.zsh ? Integer.Refused() : follow(items[0] ?? '')),
                }),
        ),
        Match.orElse((written) => {
            const numeral = /^(?<sign>[-+]?)(?:(?<plain>0[xX][\da-fA-F]+|0|[1-9]\d*)|(?<binary>0[bB][01]+)|(?<leading>0\d+)|(?<radix>\d+)#(?<places>[\w@]+))$/u;
            const { sign = '', plain, binary, leading, radix, places = '' } = numeral.exec(written)?.groups ?? {};
            const magnitude = Match.value({ plain, binary, leading, radix }).pipe(
                Match.when({ plain: Match.string }, (found) => BigInt(found.plain)),
                Match.when({ binary: Match.string }, (found) => (dialect.zsh ? BigInt(found.binary) : Integer.Unknown())),
                Match.when({ leading: Match.string }, (found) => Option.getOrElse(Option.liftThrowable(BigInt)(`${dialect.options.octalzeroes ? '0o' : ''}${found.leading}`), () => Integer.Refused())),
                Match.when({ radix: Match.string }, (found) => {
                    const base = Number.Number(found.radix);
                    const caseless = digits.indexOf('A');
                    const values = [...places].map((digit) => digits.indexOf(base <= caseless ? digit.toLowerCase() : digit));
                    return Number.between(base, { minimum: 2, maximum: dialect.zsh ? caseless : digits.length }) && values.every(Number.isLessThan(base)) ? values.reduce((sum, place) => sum * BigInt(base) + BigInt(place), 0n) : exceed(dialect);
                }),
                Match.orElse(() => Integer.Unknown()),
            );
            return wrap(Predicate.isBigInt(magnitude) ? BigInt(`${sign}1`) * magnitude : magnitude);
        }),
    );
};
const store = (target: ArithmExpr | null, [scope, value]: Outcome): Outcome => {
    const part = target?.type === 'Word' && target.parts.length === 1 ? target.parts[0] : undefined;
    const held = value._tag === 'Known' ? Binding.Known({ value: `${value.value}` }) : arithmetic;
    return [part?.type === 'Lit' && Scope.identifier.test(part.value) ? scope.set(part.value, held) : scope, value];
};
const evaluate = (expression: ArithmExpr | null, scope: Scope, at: { readonly dialect: Dialect; readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>] }): Outcome =>
    Match.value(expression).pipe(
        Match.withReturnType<Outcome>(),
        Match.when(null, () => [scope, wrap(0n)]),
        Match.discriminatorsExhaustive('type')({
            Word: (word) => {
                const [next, text] = at.text(word, scope);
                const quoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !at.dialect.supports('quotedArithmetic')));
                const written = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
                return [next, quoted ? Integer.Refused() : Option.match(written, { onNone: () => Integer.Unknown(), onSome: (raw) => read(raw, { scope: next, dialect: at.dialect }) })];
            },
            ParenArithm: ({ x }) => evaluate(x, scope, at),
            UnaryArithm: ({ op, post, x }) => {
                const [next, value] = evaluate(x, scope, at);
                const result = lift([value], unary[op]);
                return [op === UnAritOperator.Inc || op === UnAritOperator.Dec ? store(x, [next, result])[0] : next, post ? value : result];
            },
            BinaryArithm: (node) => {
                const [after, left] = evaluate(node.op === BinAritOperator.Assgn ? null : node.x, scope, at);
                const choose = (branches: readonly (ArithmExpr | null)[], taken: (value: bigint) => Outcome): Outcome =>
                    Integer.$match(left, {
                        Refused: (): Outcome => [after, left],
                        Unknown: (): Outcome => [branches.reduce((widened, branch) => HashMap.reduce(evaluate(branch, after, at)[0].variables, widened, (merged, value, held) => (after.variables.pipe(HashMap.get(held), Option.contains(value)) ? merged : merged.set(held, arithmetic))), after), left],
                        Known: ({ value }) => taken(value),
                    });
                return UndefinedOr.match(operators.get(node.op), {
                    onUndefined: () =>
                        Match.value(node).pipe(
                            Match.when({ op: BinAritOperator.TernQuest, y: { type: 'BinaryArithm', op: BinAritOperator.TernColon } }, ({ y: { x, y } }) => choose([x, y], (value) => evaluate(value === 0n ? y : x, after, at))),
                            Match.orElse((): Outcome => [after, Integer.Unknown()]),
                        ),
                    onDefined: ({ apply, settles, stores }) => {
                        const both = (): Outcome => {
                            const [end, right] = evaluate(node.y, after, at);
                            return [end, lift([left, right], (x, y) => apply(x, y, at.dialect))];
                        };
                        const result = UndefinedOr.match(settles, { onUndefined: both, onDefined: (settled) => choose([node.y], (value) => (settled(value) ? [after, wrap(value !== 0n)] : both())) });
                        return stores ? store(node.x, result) : result;
                    },
                });
            },
            CallArithm: () => [scope, Integer.Unknown()],
            FlagsArithm: () => [scope, Integer.Unknown()],
        }),
    );
const { Known, Unknown, Refused, $is, $match } = Data.taggedEnum<Integer>();
const Integer = { Known, Unknown, Refused, $is, $match, evaluate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Integer };
