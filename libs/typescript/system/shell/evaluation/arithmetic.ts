import { Array, Data, Equal, HashMap, HashSet, Match, Number, Option, Predicate, String, Struct } from 'effect';
import { type ArithmExpr, BinAritOperator, type BinaryArithm, LangVariant, UnAritOperator, type UnaryArithm, type Word } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome = readonly [Scope, Integer];
type Value = bigint | boolean | Integer;
type Apply = (x: bigint, y: bigint, zsh: boolean) => Value;
type PlainOperator = Exclude<BinAritOperator, typeof BinAritOperator.Assgn | typeof BinAritOperator.Comma | typeof BinAritOperator.AndArit | typeof BinAritOperator.OrArit | typeof BinAritOperator.AndBoolAssgn | typeof BinAritOperator.OrBoolAssgn | typeof BinAritOperator.TernQuest | typeof BinAritOperator.TernColon>;
interface Operands {
    readonly dialect: Dialect;
    readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const bits = 64;
const digits = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ@_';
const identifier = /^[A-Za-z_]\w*$/u;
const arithmetic = HashSet.make(Origin.Arithmetic());

// --- [MODELS] --------------------------------------------------------------------------

type Integer = Data.TaggedEnum<{ Known: { readonly value: bigint }; Unknown: object; Refused: object }>;
const { Known, Unknown, Refused, $is, $match } = Data.taggedEnum<Integer>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Predicate.isObject(value) ? value : Known({ value: BigInt.asIntN(bits, BigInt(value)) }));
const exceed = (zsh: boolean) => (zsh ? Unknown() : Refused());
const raise: Apply = (x, y, zsh) => (y < 0n ? exceed(zsh) : Array.makeBy(bits, BigInt).reduce<readonly [bigint, bigint]>(([result, square], bit) => [((y >> bit) & 1n) === 1n ? BigInt.asIntN(bits, result * square) : result, BigInt.asIntN(bits, square * square)], [1n, x])[0]);
const unary = {
    [UnAritOperator.Not]: (x) => x === 0n,
    [UnAritOperator.BitNegation]: (x) => ~x,
    [UnAritOperator.Minus]: (x) => -x,
    [UnAritOperator.Plus]: (x) => x,
    [UnAritOperator.Inc]: (x) => x + 1n,
    [UnAritOperator.Dec]: (x) => x - 1n,
} as const satisfies Record<UnAritOperator, (x: bigint) => Value>;
const op = (apply: Apply, stores = false) => ({ apply, stores });
const add: Apply = (x, y) => x + y;
const sub: Apply = (x, y) => x - y;
const mul: Apply = (x, y) => x * y;
const quo: Apply = (x, y) => (y === 0n ? Refused() : x / y);
const rem: Apply = (x, y) => (y === 0n ? Refused() : x % y);
const shl: Apply = (x, y) => x << (y & BigInt(bits - 1));
const shr: Apply = (x, y) => x >> (y & BigInt(bits - 1));
const bitAnd: Apply = (x, y) => x & y;
const bitOr: Apply = (x, y) => x | y;
const bitXor: Apply = (x, y) => x ^ y;
const xorBool: Apply = (x, y) => (x !== 0n) !== (y !== 0n);
const operators = {
    [BinAritOperator.Add]: op(add),
    [BinAritOperator.AddAssgn]: op(add, true),
    [BinAritOperator.Sub]: op(sub),
    [BinAritOperator.SubAssgn]: op(sub, true),
    [BinAritOperator.Mul]: op(mul),
    [BinAritOperator.MulAssgn]: op(mul, true),
    [BinAritOperator.Quo]: op(quo),
    [BinAritOperator.QuoAssgn]: op(quo, true),
    [BinAritOperator.Rem]: op(rem),
    [BinAritOperator.RemAssgn]: op(rem, true),
    [BinAritOperator.Pow]: op(raise),
    [BinAritOperator.PowAssgn]: op(raise, true),
    [BinAritOperator.Shl]: op(shl),
    [BinAritOperator.ShlAssgn]: op(shl, true),
    [BinAritOperator.Shr]: op(shr),
    [BinAritOperator.ShrAssgn]: op(shr, true),
    [BinAritOperator.And]: op(bitAnd),
    [BinAritOperator.AndAssgn]: op(bitAnd, true),
    [BinAritOperator.Or]: op(bitOr),
    [BinAritOperator.OrAssgn]: op(bitOr, true),
    [BinAritOperator.Xor]: op(bitXor),
    [BinAritOperator.XorAssgn]: op(bitXor, true),
    [BinAritOperator.XorBool]: op(xorBool),
    [BinAritOperator.XorBoolAssgn]: op(xorBool, true),
    [BinAritOperator.Eql]: op((x, y) => x === y),
    [BinAritOperator.Neq]: op((x, y) => x !== y),
    [BinAritOperator.Lss]: op((x, y) => x < y),
    [BinAritOperator.Gtr]: op((x, y) => x > y),
    [BinAritOperator.Leq]: op((x, y) => x <= y),
    [BinAritOperator.Geq]: op((x, y) => x >= y),
} as const satisfies Record<PlainOperator, { readonly apply: Apply; readonly stores: boolean }>;

const lift = (values: readonly Integer[], apply: (...operands: readonly bigint[]) => Value): Integer =>
    Match.value(values).pipe(
        Match.when(Array.some($is('Refused')), () => Refused()),
        Match.when(Array.every($is('Known')), (known) => wrap(apply(...known.map(Struct.get('value'))))),
        Match.orElse(() => Unknown()),
    );
const parse = (text: string, { options, variant }: Dialect): Integer => {
    const zsh = variant === LangVariant.LangZsh;
    const numeral = /^(?<sign>[-+]?)(?:(?<hex>0[xX][\da-fA-F]+)|(?<binary>0[bB][01]+)|(?<octal>0[0-7]+)|(?<leading>0\d+)|(?<decimal>\d+)|(?<radix>\d+)#(?<places>[\w@]+))$/u;
    const { sign, hex, binary, octal, leading, decimal, radix, places = '' } = numeral.exec(text)?.groups ?? {};
    const magnitude = Match.value({ hex, binary, octal, leading, decimal, radix }).pipe(
        Match.when({ hex: Match.string }, (found) => wrap(BigInt(found.hex))),
        Match.when({ binary: Match.string }, (found) => (zsh ? wrap(BigInt(found.binary)) : Unknown())),
        Match.when({ octal: Match.string }, (found) => wrap(BigInt(options.octalzeroes ? `0o${found.octal.slice(1)}` : found.octal))),
        Match.when({ leading: Match.string }, (found) => (options.octalzeroes ? Refused() : wrap(BigInt(found.leading)))),
        Match.when({ decimal: Match.string }, (found) => wrap(BigInt(found.decimal))),
        Match.when({ radix: Match.undefined }, () => Unknown()),
        Match.orElse(({ radix: written }) => {
            const base = Number.Number(written);
            const values = [...places].map((digit) => digits.indexOf(base <= 36 ? digit.toLowerCase() : digit));
            return Number.between(base, { minimum: 2, maximum: zsh ? 36 : digits.length }) && values.every((place) => place >= 0 && place < base) ? wrap(values.reduce((sum, place) => sum * BigInt(base) + BigInt(place), 0n)) : exceed(zsh);
        }),
    );
    return sign === '-' ? lift([magnitude], (value) => -value) : magnitude;
};
const read = (text: string, scope: Scope, dialect: Dialect, visited: HashSet.HashSet<string>): Integer => {
    const follow = (value: string) => (HashSet.has(visited, text) ? Refused() : read(value.trim(), scope, dialect, HashSet.add(visited, text)));
    return Match.value(text).pipe(
        Match.when('', () => wrap(0n)),
        Match.when(
            (written) => identifier.test(written),
            (held) =>
                Binding.$match(scope.get(held), {
                    Unset: () => wrap(0n),
                    Unknown: () => Unknown(),
                    Known: ({ value }) => follow(value),
                    Listed: ({ items }) => (dialect.variant === LangVariant.LangZsh ? Refused() : follow(items[0] ?? '')),
                }),
        ),
        Match.orElse((written) => parse(written, dialect)),
    );
};
const name = (expression: ArithmExpr | null): Option.Option<string> => {
    const part = expression?.type === 'Word' && expression.parts.length === 1 ? expression.parts[0] : undefined;
    return part?.type === 'Lit' && identifier.test(part.value) ? Option.some(part.value) : Option.none();
};
const join = (start: Scope, ends: readonly Scope[]): Scope => ends.reduce((scope, end) => HashMap.reduce(end.variables, scope, (merged, value, held) => (Equal.equals(Option.some(value), HashMap.get(start.variables, held)) ? merged : merged.set(held, Binding.Unknown({ origins: arithmetic })))), start);
const store = (target: Option.Option<string>, [scope, value]: Outcome): Outcome => {
    const text = Option.map(Option.liftPredicate(value, $is('Known')), (known) => `${known.value}`);
    return [Option.match(target, { onNone: () => scope, onSome: (held) => scope.set(held, Binding.from(text, arithmetic)) }), value];
};
const evaluate = (expression: ArithmExpr | null, scope: Scope, at: Operands): Outcome =>
    Option.match(Option.fromNullOr(expression), {
        onNone: () => [scope, wrap(0n)] as const,
        onSome: Match.type<ArithmExpr>().pipe(
            Match.discriminatorsExhaustive('type')({
                Word: (word): Outcome => {
                    const [next, text] = at.text(word, scope);
                    const written = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
                    const quoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !at.dialect.supports('quotedArithmetic')));
                    return [next, quoted ? Refused() : Option.match(written, { onNone: () => Unknown(), onSome: (raw) => read(raw, next, at.dialect, HashSet.empty()) })];
                },
                ParenArithm: ({ x }) => evaluate(x, scope, at),
                UnaryArithm: (node) => step(node, scope, at),
                BinaryArithm: (node) => combine(node, scope, at),
                CallArithm: () => [scope, Unknown()] as const,
                FlagsArithm: () => [scope, Unknown()] as const,
            }),
        ),
    });
const step = (node: UnaryArithm, scope: Scope, at: Operands): Outcome => {
    const [next, value] = evaluate(node.x, scope, at);
    const result = lift([value], unary[node.op]);
    const shown = node.post ? value : result;
    return node.op === UnAritOperator.Inc || node.op === UnAritOperator.Dec ? [store(name(node.x), [next, result])[0], shown] : [next, result];
};
const combine = (node: BinaryArithm, scope: Scope, at: Operands): Outcome => {
    const zsh = at.dialect.variant === LangVariant.LangZsh;
    const [after, left] = node.op === BinAritOperator.Assgn ? ([scope, wrap(0n)] as const) : evaluate(node.x, scope, at);
    const right = (from: Scope) => evaluate(node.y, from, at);
    const choose = (branches: readonly (ArithmExpr | null)[], taken: (value: bigint) => Outcome): Outcome =>
        $match(left, {
            Refused: () => [after, left] as const,
            Unknown: () =>
                [
                    join(
                        after,
                        branches.map((branch) => evaluate(branch, after, at)[0]),
                    ),
                    left,
                ] as const,
            Known: ({ value }) => taken(value),
        });
    const short = (needs: boolean) =>
        choose([node.y], (value): Outcome => {
            const [end, result] = (value !== 0n) === needs ? right(after) : [after, wrap(!needs)];
            return [end, lift([result], (y) => y !== 0n)];
        });
    const ternary = (): Outcome => {
        const colon = node.y;
        return colon?.type === 'BinaryArithm' && colon.op === BinAritOperator.TernColon ? choose([colon.x, colon.y], (value) => evaluate(value === 0n ? colon.y : colon.x, after, at)) : [after, Unknown()];
    };
    return Match.value(node.op).pipe(
        Match.when(BinAritOperator.Assgn, () => store(name(node.x), right(scope))),
        Match.when(BinAritOperator.Comma, () => choose([node.y], () => right(after))),
        Match.when(BinAritOperator.AndArit, () => short(true)),
        Match.when(BinAritOperator.OrArit, () => short(false)),
        Match.when(BinAritOperator.AndBoolAssgn, () => store(name(node.x), short(true))),
        Match.when(BinAritOperator.OrBoolAssgn, () => store(name(node.x), short(false))),
        Match.when(BinAritOperator.TernQuest, ternary),
        Match.when(BinAritOperator.TernColon, () => [after, Unknown()] as const),
        Match.orElse((kind): Outcome => {
            const { apply, stores } = operators[kind];
            const [end, value] = right(after);
            const result = [end, lift([left, value], (x, y) => apply(x, y, zsh))] as const;
            return stores ? store(name(node.x), result) : result;
        }),
    );
};
const Integer = { Known, Unknown, Refused, $is, $match, evaluate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Integer };
