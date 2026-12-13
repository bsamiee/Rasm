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
const ordinals = new Map(Array.map([...digits], (digit, ordinal) => [digit, ordinal] as const));
const caseless = digits.indexOf('A');
const numeral = /^(?:(?<negative>-)|\+)?(?:(?<plain>0[xX][\da-fA-F]+|0|[1-9]\d*)|(?<binary>0[bB][01]+)|(?<leading>0\d+)|(?<radix>\d+)#(?<places>[\w@]+))$/u;
const arithmetic = Binding.Unknown({ origins: HashSet.make(Origin.Arithmetic()) });

// --- [MODELS] --------------------------------------------------------------------------

type Integer = Data.TaggedEnum<{ Known: { readonly value: bigint }; Unknown: object; Refused: object }>;
const { Known, Unknown, Refused, $is, $match } = Data.taggedEnum<Integer>();
const zero = Known({ value: 0n });
const unknown = Unknown();
const refused = Refused();

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrap = (value: Value): Integer => (Predicate.isObject(value) ? value : Known({ value: BigInt.asIntN(bits, BigInt(value)) }));
const exceed = ({ zsh }: Dialect) => (zsh ? unknown : refused);
const unary: Record<UnAritOperator, { readonly apply: (x: bigint) => Value; readonly stores: boolean }> = {
    [UnAritOperator.Not]: { apply: (x) => x === 0n, stores: false },
    [UnAritOperator.BitNegation]: { apply: (x) => ~x, stores: false },
    [UnAritOperator.Minus]: { apply: (x) => -x, stores: false },
    [UnAritOperator.Plus]: { apply: Function.identity, stores: false },
    [UnAritOperator.Inc]: { apply: (x) => x + 1n, stores: true },
    [UnAritOperator.Dec]: { apply: (x) => x - 1n, stores: true },
};
const operators = new Map(
    Array.flatMap(
        [
            [[BinAritOperator.Add, BinAritOperator.AddAssgn], (x, y) => x + y],
            [[BinAritOperator.Sub, BinAritOperator.SubAssgn], (x, y) => x - y],
            [[BinAritOperator.Mul, BinAritOperator.MulAssgn], (x, y) => x * y],
            [[BinAritOperator.Quo, BinAritOperator.QuoAssgn], (x, y) => (y === 0n ? refused : x / y)],
            [[BinAritOperator.Rem, BinAritOperator.RemAssgn], (x, y) => (y === 0n ? refused : x % y)],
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

const lift = Match.fn((values: readonly Integer[], _apply: (...operands: readonly bigint[]) => Value) => values).pipe(
    Match.when(Array.some($is('Refused')), () => refused),
    Match.when(Array.every($is('Known')), (known, _, apply) => wrap(apply(...known.map(Struct.get('value'))))),
    Match.orElse(() => unknown),
);
const magnitude = Match.fn(({ plain, binary, leading, radix, places }: Partial<NonNullable<RegExpExecArray['groups']>>, _dialect: Dialect) => ({ plain, binary, leading, radix, places })).pipe(
    Match.when({ plain: Match.string }, ({ plain }) => BigInt(plain)),
    Match.when({ binary: Match.string }, ({ binary }, _, { zsh }) => (zsh ? BigInt(binary) : unknown)),
    Match.when({ leading: Match.string }, ({ leading }, _, { options }) => Option.getOrElse(Option.liftThrowable(BigInt)(`${options.octalzeroes ? '0o' : ''}${leading}`), () => refused)),
    Match.when({ radix: Match.string, places: Match.string }, ({ radix, places }, _, dialect) => {
        const base = Number.Number(radix);
        const values = Number.between(base, { minimum: 2, maximum: dialect.zsh ? caseless : digits.length }) ? Option.all(Array.map([...(base <= caseless ? places.toLowerCase() : places)], (digit) => Option.filter(Option.fromUndefinedOr(ordinals.get(digit)), Number.isLessThan(base)))) : Option.none();
        return Option.match(values, { onNone: () => exceed(dialect), onSome: (each) => Array.reduce(each, 0n, (sum, value) => sum * BigInt(base) + BigInt(value)) });
    }),
    Match.orElse(() => unknown),
);
const read: (text: string, at: { readonly scope: Scope; readonly dialect: Dialect; readonly visited: HashSet.HashSet<string> }) => Integer = Match.fn((...[text]: Parameters<typeof read>) => text).pipe(
    Match.when('', () => zero),
    Match.when(
        (held: string) => Scope.identifier.test(held),
        (held, _, { scope, dialect, visited }) => {
            const follow = (value: string) => (HashSet.has(visited, held) ? refused : read(value.trim(), { scope, dialect, visited: HashSet.add(visited, held) }));
            return Binding.$match(scope.get(held), {
                Unset: () => zero,
                Unknown: () => unknown,
                Known: ({ value }) => follow(value),
                Listed: ({ items }) => (dialect.zsh ? refused : follow(items[0] ?? '')),
            });
        },
    ),
    Match.orElse((written, _, { dialect }) => {
        const groups = numeral.exec(written)?.groups ?? {};
        const found = magnitude(groups, dialect);
        return wrap(Predicate.isBigInt(found) && Predicate.isString(groups['negative']) ? -found : found);
    }),
);
const store = (target: ArithmExpr | null, [scope, value]: Outcome): Outcome => {
    const parts = Option.liftPredicate(target?.type === 'Word' ? target.parts : Array.empty<Word['parts'][number]>(), Predicate.isTupleOf(1));
    const held = value._tag === 'Known' ? Binding.Known({ value: `${value.value}` }) : arithmetic;
    return [Option.match(parts, { onNone: () => scope, onSome: ([part]) => (part.type === 'Lit' && Scope.identifier.test(part.value) ? scope.set(part.value, held) : scope) }), value];
};
const choose = ([after, left]: Outcome, { branches, at, taken }: { readonly branches: readonly (ArithmExpr | null)[]; readonly at: Parameters<typeof evaluate>[2]; readonly taken: (value: bigint) => Outcome }): Outcome =>
    $match(left, {
        Refused: (): Outcome => [after, left],
        Unknown: (): Outcome => [branches.reduce((widened, branch) => HashMap.reduce(evaluate(branch, after, at)[0].variables, widened, (merged, value, held) => (after.variables.pipe(HashMap.get(held), Option.contains(value)) ? merged : merged.set(held, arithmetic))), after), left],
        Known: ({ value }) => taken(value),
    });
const evaluate: (expression: ArithmExpr | null, scope: Scope, at: { readonly dialect: Dialect; readonly text: (word: Word, scope: Scope) => readonly [Scope, Option.Option<string>] }) => Outcome = Match.fn((...[expression]: Parameters<typeof evaluate>) => expression).pipe(
    Match.withReturnType<Outcome>(),
    Match.when(null, (_, __, scope) => [scope, zero]),
    Match.when({ type: 'BinaryArithm', op: BinAritOperator.TernQuest, y: { type: 'BinaryArithm', op: BinAritOperator.TernColon } }, ({ x, y }, _, scope, at) => {
        const head = evaluate(x, scope, at);
        return choose(head, { branches: [y.x, y.y], at, taken: (value) => evaluate(value === 0n ? y.y : y.x, head[0], at) });
    }),
    Match.discriminatorsExhaustive('type')({
        Word: (word, _, scope, at) => {
            const [next, text] = at.text(word, scope);
            const quoted = word.parts.some((part) => part.type === 'SglQuoted' || (part.type === 'DblQuoted' && !at.dialect.supports('quotedArithmetic')));
            const written = text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
            return [next, quoted ? refused : Option.match(written, { onNone: () => unknown, onSome: (raw) => read(raw, { scope: next, dialect: at.dialect, visited: HashSet.empty() }) })];
        },
        ParenArithm: ({ x }, _, scope, at) => evaluate(x, scope, at),
        UnaryArithm: ({ op, post, x }, _, scope, at) => {
            const [next, value] = evaluate(x, scope, at);
            const { apply, stores } = unary[op];
            const result = lift([value], apply);
            return [stores ? store(x, [next, result])[0] : next, post ? value : result];
        },
        BinaryArithm: (node, _, scope, at) => {
            const head = evaluate(node.op === BinAritOperator.Assgn ? null : node.x, scope, at);
            const [after, left] = head;
            return UndefinedOr.match(operators.get(node.op), {
                onUndefined: (): Outcome => [after, unknown],
                onDefined: ({ apply, settles, stores }) => {
                    const both = (): Outcome => {
                        const [end, right] = evaluate(node.y, after, at);
                        return [end, lift([left, right], (x, y) => apply(x, y, at.dialect))];
                    };
                    const result = UndefinedOr.match(settles, { onUndefined: both, onDefined: (settled) => choose(head, { branches: [node.y], at, taken: (value) => (settled(value) ? [after, wrap(value !== 0n)] : both()) }) });
                    return stores ? store(node.x, result) : result;
                },
            });
        },
        CallArithm: (_, __, scope) => [scope, unknown],
        FlagsArithm: (_, __, scope) => [scope, unknown],
    }),
);
const Integer = { Known, Unknown, Refused, $is, $match, evaluate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Integer };
