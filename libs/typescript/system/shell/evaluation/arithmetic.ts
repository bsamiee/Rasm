import { Array, Data, Equal, HashMap, HashSet, Match, Number, Option, Predicate, String, Struct } from 'effect';
import { type ArithmExpr, BinAritOperator, UnAritOperator, type Word } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome = readonly [Scope, Integer];
type Value = bigint | boolean | Integer;
type Apply = (x: bigint, y: bigint, zsh: boolean) => Value;

// --- [CONSTANTS] -----------------------------------------------------------------------

const bits = 64;
const digits = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const arithmetic = HashSet.make(Origin.Arithmetic());

// --- [MODELS] --------------------------------------------------------------------------

type Integer = Data.TaggedEnum<{ Known: { readonly value: bigint }; Unknown: object; Refused: object }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Predicate.isObject(value) ? value : Integer.Known({ value: BigInt.asIntN(bits, BigInt(value)) }));
const exceed = (zsh: boolean) => (zsh ? Integer.Unknown() : Integer.Refused());
const unary: Record<UnAritOperator, (x: bigint) => Value> = {
    [UnAritOperator.Not]: (x) => x === 0n,
    [UnAritOperator.BitNegation]: (x) => ~x,
    [UnAritOperator.Minus]: (x) => -x,
    [UnAritOperator.Plus]: (x) => x,
    [UnAritOperator.Inc]: (x) => x + 1n,
    [UnAritOperator.Dec]: (x) => x - 1n,
};
const operators = new Map<BinAritOperator, { readonly apply: Apply; readonly stores: boolean }>([
    ...(
        [
            [BinAritOperator.Add, BinAritOperator.AddAssgn, (x, y) => x + y],
            [BinAritOperator.Sub, BinAritOperator.SubAssgn, (x, y) => x - y],
            [BinAritOperator.Mul, BinAritOperator.MulAssgn, (x, y) => x * y],
            [BinAritOperator.Quo, BinAritOperator.QuoAssgn, (x, y) => (y === 0n ? Integer.Refused() : x / y)],
            [BinAritOperator.Rem, BinAritOperator.RemAssgn, (x, y) => (y === 0n ? Integer.Refused() : x % y)],
            [BinAritOperator.Pow, BinAritOperator.PowAssgn, (x, y, zsh) => (y < 0n ? exceed(zsh) : Array.makeBy(bits, BigInt).reduce<readonly [bigint, bigint]>(([result, square], bit) => [((y >> bit) & 1n) === 1n ? BigInt.asIntN(bits, result * square) : result, BigInt.asIntN(bits, square * square)], [1n, x])[0])],
            [BinAritOperator.Shl, BinAritOperator.ShlAssgn, (x, y) => x << (y & BigInt(bits - 1))],
            [BinAritOperator.Shr, BinAritOperator.ShrAssgn, (x, y) => x >> (y & BigInt(bits - 1))],
            [BinAritOperator.And, BinAritOperator.AndAssgn, (x, y) => x & y],
            [BinAritOperator.Or, BinAritOperator.OrAssgn, (x, y) => x | y],
            [BinAritOperator.Xor, BinAritOperator.XorAssgn, (x, y) => x ^ y],
            [BinAritOperator.XorBool, BinAritOperator.XorBoolAssgn, (x, y) => (x !== 0n) !== (y !== 0n)],
        ] satisfies readonly (readonly [BinAritOperator, BinAritOperator, Apply])[]
    ).flatMap(([plain, assign, apply]) => [[plain, { apply, stores: false }] as const, [assign, { apply, stores: true }] as const]),
    [BinAritOperator.Eql, { apply: (x, y) => x === y, stores: false }],
    [BinAritOperator.Neq, { apply: (x, y) => x !== y, stores: false }],
    [BinAritOperator.Lss, { apply: (x, y) => x < y, stores: false }],
    [BinAritOperator.Gtr, { apply: (x, y) => x > y, stores: false }],
    [BinAritOperator.Leq, { apply: (x, y) => x <= y, stores: false }],
    [BinAritOperator.Geq, { apply: (x, y) => x >= y, stores: false }],
]);

const lift = (values: readonly Integer[], apply: (...operands: readonly bigint[]) => Value): Integer =>
    Match.value(values).pipe(
        Match.when(Array.some(Integer.$is('Refused')), () => Integer.Refused()),
        Match.when(Array.every(Integer.$is('Known')), (known) => wrap(apply(...known.map(Struct.get('value'))))),
        Match.orElse(() => Integer.Unknown()),
    );
const read =
    (scope: Scope, dialect: Dialect) =>
    (text: string, visited: HashSet.HashSet<string>): Integer => {
        const follow = (value: string) => (HashSet.has(visited, text) ? Integer.Refused() : read(scope, dialect)(value.trim(), HashSet.add(visited, text)));
        return Match.value(text).pipe(
            Match.when('', () => wrap(0n)),
            Match.when(
                (written) => Scope.identifier.test(written),
                (held) =>
                    Binding.$match(scope.get(held), {
                        Unset: () => wrap(0n),
                        Unknown: () => Integer.Unknown(),
                        Known: ({ value }) => follow(value),
                        Listed: ({ items }) => (dialect.zsh ? Integer.Refused() : follow(items[0] ?? '')),
                    }),
            ),
            Match.orElse(() => {
                const { options, zsh } = dialect;
                const numeral = /^(?<sign>[-+]?)(?:(?<hex>0[xX][\da-fA-F]+)|(?<binary>0[bB][01]+)|(?<octal>0[0-7]+)|(?<leading>0\d+)|(?<decimal>\d+)|(?<radix>\d+)#(?<places>[\w@]+))$/u;
                const { sign, hex, binary, octal, leading, decimal, radix, places = '' } = numeral.exec(text)?.groups ?? {};
                const magnitude = Match.value({ hex, binary, octal, leading, decimal, radix }).pipe(
                    Match.when({ hex: Match.string }, (found) => wrap(BigInt(found.hex))),
                    Match.when({ binary: Match.string }, (found) => (zsh ? wrap(BigInt(found.binary)) : Integer.Unknown())),
                    Match.when({ octal: Match.string }, (found) => wrap(BigInt(options.octalzeroes ? `0o${found.octal.slice(1)}` : found.octal))),
                    Match.when({ leading: Match.string }, (found) => (options.octalzeroes ? Integer.Refused() : wrap(BigInt(found.leading)))),
                    Match.when({ decimal: Match.string }, (found) => wrap(BigInt(found.decimal))),
                    Match.when({ radix: Match.undefined }, () => Integer.Unknown()),
                    Match.orElse((found) => {
                        const base = Number.Number(found.radix);
                        const values = [...places].map((digit) => digits.indexOf(base <= 36 ? digit.toLowerCase() : digit));
                        return Number.between(base, { minimum: 2, maximum: zsh ? 36 : digits.length }) && values.every((place) => place >= 0 && place < base) ? wrap(values.reduce((sum, place) => sum * BigInt(base) + BigInt(place), 0n)) : exceed(zsh);
                    }),
                );
                return sign === '-' ? lift([magnitude], (value) => -value) : magnitude;
            }),
        );
    };
const name = (expression: ArithmExpr | null): Option.Option<string> => {
    const part = expression?.type === 'Word' && expression.parts.length === 1 ? expression.parts[0] : undefined;
    return part?.type === 'Lit' && Scope.identifier.test(part.value) ? Option.some(part.value) : Option.none();
};
const store = (target: Option.Option<string>, [scope, value]: Outcome): Outcome => {
    const text = Option.map(Option.liftPredicate(value, Integer.$is('Known')), (known) => `${known.value}`);
    return [Option.match(target, { onNone: () => scope, onSome: (held) => scope.set(held, Binding.from(text, arithmetic)) }), value];
};
const evaluate = (expression: ArithmExpr | null, scope: Scope, at: { readonly dialect: Dialect; readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>] }): Outcome =>
    Option.match(Option.fromNullOr(expression), {
        onNone: () => [scope, wrap(0n)] as const,
        onSome: Match.type<ArithmExpr>().pipe(
            Match.discriminatorsExhaustive('type')({
                Word: (word): Outcome => {
                    const [next, text] = at.text(word, scope);
                    const written = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
                    const quoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !at.dialect.supports('quotedArithmetic')));
                    return [next, quoted ? Integer.Refused() : Option.match(written, { onNone: () => Integer.Unknown(), onSome: (raw) => read(next, at.dialect)(raw, HashSet.empty()) })];
                },
                ParenArithm: ({ x }) => evaluate(x, scope, at),
                UnaryArithm: (node): Outcome => {
                    const [next, value] = evaluate(node.x, scope, at);
                    const result = lift([value], unary[node.op]);
                    const shown = node.post ? value : result;
                    return node.op === UnAritOperator.Inc || node.op === UnAritOperator.Dec ? [store(name(node.x), [next, result])[0], shown] : [next, result];
                },
                BinaryArithm: (node): Outcome => {
                    const [after, left] = node.op === BinAritOperator.Assgn ? ([scope, wrap(0n)] as const) : evaluate(node.x, scope, at);
                    const right = (from: Scope) => evaluate(node.y, from, at);
                    const choose = (branches: readonly (ArithmExpr | null)[], taken: (value: bigint) => Outcome): Outcome =>
                        Integer.$match(left, {
                            Refused: () => [after, left] as const,
                            Unknown: () =>
                                [
                                    branches
                                        .map((branch) => evaluate(branch, after, at)[0])
                                        .reduce((widened, end) => HashMap.reduce(end.variables, widened, (merged, value, held) => (Equal.equals(Option.some(value), HashMap.get(after.variables, held)) ? merged : merged.set(held, Binding.Unknown({ origins: arithmetic })))), after),
                                    left,
                                ] as const,
                            Known: ({ value }) => taken(value),
                        });
                    const short = (needs: boolean) =>
                        choose([node.y], (value): Outcome => {
                            const [end, result] = (value !== 0n) === needs ? right(after) : [after, wrap(!needs)];
                            return [end, lift([result], (y) => y !== 0n)];
                        });
                    return Match.value(node.op).pipe(
                        Match.when(BinAritOperator.Assgn, () => store(name(node.x), right(scope))),
                        Match.when(BinAritOperator.Comma, () => choose([node.y], () => right(after))),
                        Match.when(BinAritOperator.AndArit, () => short(true)),
                        Match.when(BinAritOperator.OrArit, () => short(false)),
                        Match.when(BinAritOperator.AndBoolAssgn, () => store(name(node.x), short(true))),
                        Match.when(BinAritOperator.OrBoolAssgn, () => store(name(node.x), short(false))),
                        Match.when(BinAritOperator.TernQuest, (): Outcome => {
                            const colon = node.y;
                            return colon?.type === 'BinaryArithm' && colon.op === BinAritOperator.TernColon ? choose([colon.x, colon.y], (value) => evaluate(value === 0n ? colon.y : colon.x, after, at)) : [after, Integer.Unknown()];
                        }),
                        Match.when(BinAritOperator.TernColon, () => [after, Integer.Unknown()] as const),
                        Match.orElse((kind): Outcome =>
                            Option.match(Option.fromUndefinedOr(operators.get(kind)), {
                                onNone: () => [after, Integer.Unknown()],
                                onSome: ({ apply, stores }) => {
                                    const [end, value] = right(after);
                                    const result = [end, lift([left, value], (x, y) => apply(x, y, at.dialect.zsh))] as const;
                                    return stores ? store(name(node.x), result) : result;
                                },
                            }),
                        ),
                    );
                },
                CallArithm: () => [scope, Integer.Unknown()] as const,
                FlagsArithm: () => [scope, Integer.Unknown()] as const,
            }),
        ),
    });
const { Known, Unknown, Refused, $is, $match } = Data.taggedEnum<Integer>();
const Integer = { Known, Unknown, Refused, $is, $match, evaluate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Integer };
