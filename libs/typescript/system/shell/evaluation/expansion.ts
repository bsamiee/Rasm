import { Array, Boolean, Data, Filter, Function, HashMap, HashSet, Iterable, Match, Option, pipe, Predicate, Record, String, Struct, Tuple, UndefinedOr } from 'effect';
import { type ArithmExpr, type DblQuoted, LangVariant, type Lit, type ParamExp, ParExpOperator, ParNamesOperator, type SglQuoted, type Word, type WordPart } from 'sh-syntax';
import { Integer } from '#/evaluation/arithmetic';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Segment = Extract<Chunk, { readonly _tag: 'Text' | 'Unknown' }>;
type Step = readonly [Scope, readonly Chunk[]];
type Alternatives = Option.Option<readonly (readonly WordPart[])[]>;
type Operator = (exp: ParamExp, frame: Frame, plain: boolean) => (carry: Carry) => Carry;
type Splitting = { readonly fields: readonly Draft[]; readonly current: Draft; readonly edge: 'Field' | 'Start' | 'Closed' | 'Separated'; readonly exact: boolean };
type Site = { readonly braces: boolean; readonly split: boolean; readonly single: boolean; readonly sole: boolean; readonly tilde: boolean; readonly colons: boolean; readonly named: boolean; readonly heredoc: Option.Option<boolean>; readonly glob: Option.Option<Option.Option.Value<Field['matching']>['_tag']> };
type Frame = { readonly dialect: Dialect; readonly site: Site; readonly quoted: boolean; readonly result: boolean; readonly secret: (part: WordPart) => boolean };
type Carry = { readonly value: Parameter; readonly scope: Scope; readonly splice: Option.Option<readonly Chunk[]> };
type Draft = { readonly segments: readonly Segment[]; readonly certain: boolean };
type Braces = { readonly dialect: Dialect; readonly split: (node: Word | DblQuoted) => Option.Option<Word> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const spaces = ' \t\n';

// --- [MODELS] --------------------------------------------------------------------------

type Chunk = Data.TaggedEnum<{
    Text: { readonly text: string; readonly quoted: boolean; readonly split: boolean; readonly glob: boolean; readonly secret: boolean };
    Unknown: { readonly origin: Origin; readonly certain: boolean; readonly many: boolean };
    Break: { readonly split: boolean };
    Items: { readonly items: readonly string[]; readonly spread: boolean };
    Refusal: Parameter['refusals'][number];
}>;
const Chunk = Data.taggedEnum<Chunk>();

type Expansion = Data.TaggedEnum<{
    Expanded: { readonly fields: readonly Field[]; readonly exact: boolean; readonly refusals: readonly Origin[] };
    Refused: { readonly origin: Origin };
}>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTEXT]

const place = {
    Operand: (): Site => ({ braces: false, split: false, single: true, sole: false, tilde: true, colons: false, named: false, heredoc: Option.none(), glob: Option.none() }),
    Argument: ({ options, variant }: Dialect): Site => ({ ...place.Operand(), braces: options.braceexpand, split: true, single: false, named: variant === LangVariant.LangBash && !options.posix, glob: Option.some('Paths') }),
    Redirect: ({ options }: Dialect): Site => ({ ...place.Operand(), braces: options.braceexpand, split: !options.posix, single: false, sole: !options.multios, glob: Option.liftPredicate('Paths' as const, () => !options.posix) }),
    Assignment: (): Site => ({ ...place.Operand(), colons: true }),
    Pattern: (): Site => ({ ...place.Operand(), glob: Option.some('Strings') }),
    Heredoc: (): Site => ({ ...place.Operand(), tilde: false, heredoc: Option.some(true) }),
    VerbatimHeredoc: (): Site => ({ ...place.Operand(), tilde: false, heredoc: Option.some(false) }),
};
const quote = (text: string, secret = false) => Chunk.Text({ text, quoted: true, split: false, glob: false, secret });
const splits = ({ site, dialect }: Frame, exp?: ParamExp) => site.split && (exp?.split === 1 || (dialect.options.wordsplit && exp?.split !== 2));
const emit = (text: string, frame: Frame, exp?: ParamExp) => Chunk.Text({ text, quoted: frame.quoted, split: !frame.quoted && splits(frame, exp), glob: !frame.quoted && Option.isSome(frame.site.glob) && (exp?.globSubst === 1 || (frame.dialect.options.globsubst && exp?.globSubst !== 2)), secret: false });
const obscure = (origin: Origin, frame: Frame, exp?: ParamExp) => Chunk.Unknown({ origin, certain: frame.quoted || frame.site.single, many: !frame.site.single && !frame.quoted && splits(frame, exp) });
const spell = (chunks: readonly Chunk[], write = ({ text }: Extract<Chunk, { readonly _tag: 'Text' }>) => text): Option.Option<string> =>
    Option.map(Option.all(chunks.map(Chunk.$match({ Text: (held) => Option.some(write(held)), Break: () => Option.some(' '), Items: ({ items }) => Option.some(items.join(' ')), Unknown: () => Option.none(), Refusal: () => Option.some('') }))), Array.join(''));
const separators = (scope: Scope): Option.Option<string> => Binding.$match(scope.get('IFS'), { Unset: () => Option.some(spaces), Known: ({ value }) => Option.some(value), Listed: () => Option.none(), Unknown: () => Option.none() });

// --- [BRACES]

const limit = 10_000;
const integral = /^[-+]?\d+$/u;
const choose = (part: WordPart, braces: Braces): Alternatives =>
    Match.value(part).pipe(
        Match.when({ type: 'BraceExp', sequence: true }, (brace) => {
            const { dialect } = braces;
            return Option.flatMap(Option.all(brace.elems.map(({ parts }) => Option.liftPredicate(parts, (held): held is [Lit] => held.length === 1 && held[0]?.type === 'Lit').pipe(Option.map(([lit]) => lit.value)))), ([start = '', end = '', step]) => {
                const width = Boolean.match(dialect.supports('padding') && [start, end].some((text) => /^[-+]?0\d/u.test(text)), { onTrue: () => Math.max(start.length, end.length), onFalse: () => 0 });
                return Array.findFirst(
                    [
                        { fits: integral.test(start) && integral.test(end), read: Number, write: (value: number) => Boolean.match(value < 0, { onTrue: () => `-${`${-value}`.padStart(Math.max(width - 1, 0), '0')}`, onFalse: () => `${value}`.padStart(width, '0') }) },
                        { fits: [...start].length === 1 && [...end].length === 1 && (step === undefined || !dialect.zsh), read: (text: string) => text.codePointAt(0) ?? 0, write: (code: number) => Boolean.match(code === 0x5c && !dialect.zsh, { onTrue: () => '', onFalse: () => globalThis.String.fromCodePoint(code) }) },
                    ],
                    Struct.get('fits'),
                ).pipe(
                    Option.product(UndefinedOr.match(step, { onUndefined: () => Option.some(1), onDefined: (given) => Option.liftPredicate(Number(given), () => integral.test(given) && dialect.supports('steps')) })),
                    Option.match({
                        onNone: () => Option.some([`{${[start, end, ...Array.fromNullishOr(step)].join('..')}}`]),
                        onSome: ([{ read, write }, stride]) => {
                            const [from, to, gap] = [read(start), read(end), Math.abs(stride) || 1];
                            const count = Math.floor(Math.abs(to - from) / gap) + 1;
                            return Option.liftPredicate(count, () => count <= limit && [from, to, stride].every(Number.isSafeInteger)).pipe(
                                Option.map(Array.makeBy((index) => write(from + Math.sign(to - from || 1) * index * gap))),
                                Option.map((values) => Boolean.match(dialect.zsh && stride < 0, { onTrue: () => Array.reverse(values), onFalse: () => values })),
                            );
                        },
                    }),
                    Option.filter(() => !(dialect.zsh && step === '0' && dialect.supports('steps'))),
                    Option.map(Array.map((value): readonly SglQuoted[] => [{ type: 'SglQuoted', start: brace.start, end: brace.end, left: brace.lbrace, right: brace.rbrace, dollar: false, value }])),
                );
            });
        }),
        Match.when({ type: 'BraceExp' }, ({ elems }) => Option.map(Option.all(elems.map(({ parts }) => alternate(parts, braces, choose))), Array.flatten)),
        Match.when({ type: 'Lit', value: (value: string) => braces.dialect.options.braceccl && /\{[^{},]+\}/u.test(value) }, () => Option.none()),
        Match.when({ type: 'DblQuoted' }, (quoted) =>
            Array.match(
                braces.dialect.exposed([quoted]).filter((exposed) => Option.isSome(braces.split(exposed.quoted))),
                {
                    onEmpty: () => Option.some([[quoted]]),
                    onNonEmpty: (split) =>
                        Option.liftPredicate(quoted.parts, () => !split.some((exposed) => exposed.within === 'CmdSubst' || exposed.quoted.parts.some((inner) => inner.type === 'Lit' && inner.value.includes("'")))).pipe(
                            Option.flatMap((parts) => alternate(parts, braces, unfold)),
                            Option.map(Array.map((parts) => [{ ...quoted, parts: [...parts] }])),
                        ),
                },
            ),
        ),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const unfold = (part: WordPart, braces: Braces): Alternatives =>
    Match.value(part).pipe(
        Match.when({ type: 'DblQuoted' }, (quoted) =>
            Option.match(braces.split(quoted), {
                onNone: () => Option.some([[quoted]]),
                onSome: ({ parts }) =>
                    Option.map(
                        alternate(parts, braces, choose),
                        Array.map((held) => [{ ...quoted, parts: [...held] }]),
                    ),
            }),
        ),
        Match.when({ type: 'ParamExp' }, (exp) =>
            Option.all([reword(exp.exp?.word, braces), reword(exp.repl?.orig, braces), reword(exp.repl?.with, braces)]).pipe(
                Option.filter((lists) => lists.reduce((size, { length }) => size * length, 1) <= limit),
                Option.map(([words, origs, withs]) => Array.cartesianWith(Array.cartesian(words, origs), withs, ([word, orig], replaced) => [{ ...exp, exp: exp.exp && { ...exp.exp, word }, repl: exp.repl && { ...exp.repl, orig, with: replaced } }])),
            ),
        ),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const reword = (word: Word | null | undefined, braces: Braces): Option.Option<readonly (Word | null)[]> => Option.match(Option.fromNullishOr(word), { onNone: () => Option.some([null]), onSome: (held) => alternate(held.parts, braces, unfold).pipe(Option.map(Array.map((parts) => ({ ...held, parts: [...parts] })))) });
const alternate = (parts: readonly WordPart[], braces: Braces, pick: (part: WordPart, braces: Braces) => Alternatives): Alternatives =>
    parts.reduce<Alternatives>(
        (prefixes, part) => Option.flatMap(prefixes, (heads) => Option.filter(pick(part, braces), (tails) => heads.length * tails.length <= limit).pipe(Option.map((tails) => Array.cartesianWith(heads, tails, (head: readonly WordPart[], tail: readonly WordPart[]) => Array.appendAll(head, tail))))),
        Option.some([[]]),
    );

// --- [PARAMETERS]

const spreads: Record.ReadonlyRecord<string, boolean> = { '@': true, '*': false };
const calculate = (expression: ArithmExpr | null, scope: Scope, frame: Frame) => Integer.evaluate(expression, scope, { dialect: frame.dialect, text: (word, from) => Tuple.evolve(expandWord(word, from, frame), [undefined, spell]) });
const look = (exp: ParamExp, scope: Scope, frame: Frame): readonly [Scope, Parameter] => {
    const direct = Parameter.read(exp.param?.value ?? '', scope);
    const base = Match.value(exp).pipe(
        Match.when({ nestedParam: { type: 'ParamExp' } }, ({ nestedParam }) => direct.adopt(look(nestedParam, scope, frame)[1])),
        Match.when({ nestedParam: Match.defined }, () => direct.obscure({ many: false, origin: Origin.Substitution({ programs: [] }) })),
        Match.whenOr({ excl: true, index: Match.defined }, { excl: true, names: (names: ParNamesOperator) => names !== ParNamesOperator.None }, () => direct.obscure({ many: true })),
        Match.when({ excl: true }, () => direct.refer(scope)),
        Match.orElse(() => direct),
    );
    return Option.match(Option.fromNullOr(exp.index), {
        onNone: () => [scope, Boolean.match(direct.named && !frame.dialect.zsh, { onTrue: () => base.first(), onFalse: () => base })],
        onSome: (index) =>
            Option.liftPredicate(index, (held): held is Word & { readonly parts: readonly [Lit] } => held.type === 'Word' && held.parts.length === 1 && held.parts[0]?.type === 'Lit').pipe(
                Option.flatMap(({ parts: [{ value }] }) => Record.get(spreads, value)),
                Option.match({ onSome: (spread) => [scope, base.spread(spread)], onNone: () => Tuple.evolve(calculate(index, scope, frame), [undefined, (position) => base.index(position, frame.dialect)]) }),
            ),
    });
};
const expandPattern = (pattern: readonly WordPart[] | undefined, carry: Carry, frame: Frame): readonly [Carry, Option.Option<Field>] =>
    UndefinedOr.match(pattern, {
        onUndefined: () => [carry, Option.none()],
        onDefined: (parts) => {
            const within = { ...frame, site: place.Pattern(), quoted: false, result: false };
            const [scope, chunks] = expandParts(parts, carry.scope, within);
            return [{ ...carry, scope, value: carry.value.refuse(...chunks.filter(Chunk.$is('Refusal'))) }, Option.some(Field.fromSegments(gather(chunks).segments, frame.dialect, within.site.glob))];
        },
    });
const keep: Operator = () => Function.identity;
const forget: Operator = () => (carry) => ({ ...carry, value: carry.value.obscure() });
const refuse =
    (certain: boolean): Operator =>
    () =>
    (carry) => ({ ...carry, value: carry.value.obscure().refuse({ origin: carry.value.origin, certain }) });
const substitute =
    (given: boolean): Operator =>
    (exp, frame, plain) =>
    ({ value, scope }) => {
        const [next, chunks] = Option.fromNullishOr(exp.exp?.word).pipe(Option.filter(Function.constant(given)), Option.match({ onNone: (): Step => [scope, []], onSome: ({ parts }) => expandParts(parts, scope, { ...frame, result: true }) }));
        return Boolean.match(plain, {
            onTrue: () => ({ value, scope: next, splice: Option.some(Array.match(chunks, { onEmpty: () => [Boolean.match(given, { onTrue: () => Chunk.Text({ text: '', quoted: frame.quoted, split: false, glob: false, secret: false }), onFalse: () => emit('', frame, exp) })], onNonEmpty: Function.identity })) }),
            onFalse: () => ({ value: Boolean.match(!frame.quoted && splits(frame, exp), { onTrue: () => value.obscure({ many: true }), onFalse: () => value.set(spell(chunks)) }).refuse(...chunks.filter(Chunk.$is('Refusal'))), scope: next, splice: Option.none() }),
        });
    };
const assign: Operator =
    (exp, frame) =>
    ({ value, scope, splice }) => {
        const [next, chunks] = expandWord(exp.exp?.word, scope, frame);
        const spelled = spell(chunks);
        const target = Option.liftPredicate(exp.param?.value ?? '', () => value.named && exp.index === null && exp.nestedParam === null);
        return { value: value.refuse(...chunks.filter(Chunk.$is('Refusal'))).set(Option.flatMap(target, () => spelled)), scope: Option.match(target, { onNone: () => next, onSome: (name) => next.set(name, Binding.from(spelled, [value.origin])) }), splice };
    };
const test =
    (colon: boolean, { empty, full, unknown = forget }: { readonly empty: Operator; readonly full: Operator; readonly unknown?: Operator }): Operator =>
    (exp, frame, plain) =>
    (carry) =>
        Option.match(carry.value.empty(colon), { onNone: () => unknown, onSome: Boolean.match({ onTrue: () => empty, onFalse: () => full }) })(exp, frame, plain)(carry);
const remove =
    (cut: Parameters<Parameter['remove']>[1]): Operator =>
    (exp, frame) =>
    (carry) => {
        const [next, pattern] = expandPattern(exp.exp?.word?.parts, carry, frame);
        return Option.match(pattern, { onNone: () => next, onSome: (field) => ({ ...next, value: next.value.remove(field, cut) }) });
    };
const support =
    (feature: Parameters<Dialect['supports']>[0], change: (value: Parameter, exp: ParamExp) => Parameter): Operator =>
    (exp, frame) =>
    (carry) => ({ ...carry, value: Boolean.match(frame.dialect.supports(feature), { onTrue: () => change(carry.value, exp), onFalse: () => carry.value.obscure().refuse({ origin: Origin.Unsupported(), certain: true }) }) });
const recase = (change: (text: string) => string) => support('casing', (value, exp) => Boolean.match(exp.exp?.word === null, { onTrue: () => value.recase(change), onFalse: () => value.obscure() }));
const operators = {
    [ParExpOperator.DefaultUnset]: test(false, { empty: substitute(true), full: keep }),
    [ParExpOperator.DefaultUnsetOrNull]: test(true, { empty: substitute(true), full: keep }),
    [ParExpOperator.AlternateUnset]: test(false, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AlternateUnsetOrNull]: test(true, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AssignUnset]: test(false, { empty: assign, full: keep }),
    [ParExpOperator.AssignUnsetOrNull]: test(true, { empty: assign, full: keep }),
    [ParExpOperator.ErrorUnset]: test(false, { empty: refuse(true), full: keep, unknown: refuse(false) }),
    [ParExpOperator.ErrorUnsetOrNull]: test(true, { empty: refuse(true), full: keep, unknown: refuse(false) }),
    [ParExpOperator.RemSmallPrefix]: remove((step) => [0, step]),
    [ParExpOperator.RemLargePrefix]: remove((step, length) => [0, length - step]),
    [ParExpOperator.RemSmallSuffix]: remove((step, length) => [length - step, length]),
    [ParExpOperator.RemLargeSuffix]: remove((step, length) => [step, length]),
    [ParExpOperator.UpperFirst]: recase(String.capitalize),
    [ParExpOperator.UpperAll]: recase(String.toUpperCase),
    [ParExpOperator.LowerFirst]: recase(String.uncapitalize),
    [ParExpOperator.LowerAll]: recase(String.toLowerCase),
    [ParExpOperator.OtherParamOps]: support('transforms', (value) => value.obscure()),
    [ParExpOperator.MatchEmpty]: forget,
    [ParExpOperator.ArrayExclude]: forget,
    [ParExpOperator.ArrayIntersect]: forget,
} as const satisfies Record<ParExpOperator, Operator>;
// --- [WORDS]

const escapes: Record.ReadonlyRecord<string, string> = { a: '\u0007', b: '\b', e: '\u001B', E: '\u001B', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\', "'": "'", '"': '"', '?': '?' };
const byte = (value: number) => `%${value.toString(16).padStart(2, '0')}`;
const control = (character: string) => byte(Boolean.match(character === '?', { onTrue: () => 0x7f, onFalse: () => (character.codePointAt(0) ?? 0) & 0x1f }));
const ansi: Record.ReadonlyRecord<string, (escape: { readonly held: string; readonly dialect: Dialect }) => Option.Option<string>> = {
    plain: ({ held }) => Option.some(encodeURIComponent(held)),
    caret: ({ held, dialect }) => Option.some(Boolean.match(dialect.zsh, { onTrue: () => encodeURIComponent(`c${held}`), onFalse: () => control(held) })),
    chord: ({ held, dialect }) => Option.some(Boolean.match(dialect.zsh, { onTrue: () => control(held), onFalse: () => encodeURIComponent(`\\C-${held}`) })),
    meta: ({ held, dialect }) => Option.some(Boolean.match(dialect.zsh, { onTrue: () => byte(0x80 + ((held.codePointAt(0) ?? 0) & 0x7f)), onFalse: () => encodeURIComponent(`\\M-${held}`) })),
    hex: ({ held }) => Option.some(byte(Number.parseInt(held, 16))),
    octal: ({ held }) => Option.some(byte(Number.parseInt(held, 8) & 0xff)),
    point: ({ held, dialect }) => {
        const digits = held.slice(1, Boolean.match(held.startsWith('u'), { onTrue: () => 5, onFalse: () => 9 }));
        const code = Number.parseInt(digits, 16);
        const rest = encodeURIComponent(held.slice(1 + digits.length));
        const [letter, width] = Boolean.match(code < 0x1_00_00, { onTrue: () => ['u', 4] as const, onFalse: () => ['U', 8] as const });
        return Match.value({ known: dialect.supports('unicode'), converts: code <= 0x7f || dialect.supports('wide'), narrow: dialect.supports('narrow') }).pipe(
            Match.when({ known: false }, () => Option.some(encodeURIComponent(`\\${held}`))),
            Match.when({ converts: true }, () => Option.some(`${Option.getOrElse(Option.liftThrowable(() => encodeURIComponent(globalThis.String.fromCodePoint(code)))(), () => '%')}${rest}`)),
            Match.when({ narrow: true }, () => Option.liftPredicate(`${encodeURIComponent(`\\${letter}${code.toString(16).toUpperCase().padStart(width, '0')}`)}${rest}`, () => !dialect.zsh)),
            Match.orElse(() => Option.some('%')),
        );
    },
    other: ({ held, dialect }) =>
        Record.get(escapes, held).pipe(
            Option.getOrElse(() => Boolean.match(dialect.zsh, { onTrue: () => held, onFalse: () => `\\${held}` })),
            encodeURIComponent,
            Option.some,
        ),
};
const expandParts = (parts: readonly WordPart[], scope: Scope, frame: Frame): Step => {
    const { site, quoted, dialect } = frame;
    const colons = !quoted && (site.colons || (site.named && Option.exists(Array.head(parts), (part) => part.type === 'Lit' && Scope.assignment.test(part.value))));
    const items = Boolean.match(colons, {
        onTrue: () => parts.flatMap((part) => Option.liftPredicate(part, (held): held is Lit => held.type === 'Lit').pipe(Option.match({ onNone: () => [part], onSome: (lit) => lit.value.split(/(?<=:|^[A-Za-z_]\w*=)(?=~)/u).map((value): WordPart => ({ ...lit, value })) }))),
        onFalse: () => parts,
    });
    const trails = items.map((part, at) =>
        Option.liftPredicate(items[at + 1], (sibling): sibling is Lit => dialect.zsh && part.type === 'ParamExp' && part.short && sibling?.type === 'Lit').pipe(
            Option.match({ onNone: Array.empty<string>, onSome: ({ value }) => Array.fromIterable(value.matchAll(/:(?<letter>[aAcehlPqQrstu&])/guy).map(([, letter = '']) => letter)) }),
        ),
    );
    const [next, chunks] = Array.mapAccum(items, scope, (from, part, at) => {
        const secret = frame.secret(part);
        const substituted = (node: WordPart) => Origin.Substitution({ programs: from.substitutions.pipe(HashMap.get(node), Option.getOrElse(Array.empty<string>)) });
        return Match.value(part).pipe(
            Match.discriminatorsExhaustive('type')({
                Lit: (lit): Step => {
                    const text = lit.value.slice((trails[at - 1]?.length ?? 0) * 2);
                    const { prefix = '', user = '' } = Boolean.match(colons, { onTrue: () => /^(?<prefix>~(?<user>[^/\\:]*))/u, onFalse: () => /^(?<prefix>~(?<user>[^/\\]*))/u }).exec(text)?.groups ?? {};
                    const rest = text.slice(prefix.length);
                    const following = Array.get(items, at + 1);
                    const home = (of: Option.Option<string>) => [...Boolean.match(dialect.zsh && Option.isSome(of), { onTrue: () => [Chunk.Refusal({ origin: Origin.Home({ user: of }), certain: false })], onFalse: Array.empty }), Chunk.Unknown({ origin: Origin.Home({ user: of }), certain: true, many: false })];
                    const stacked = (name: string) => {
                        const unknown = (origins: HashSet.HashSet<Origin>) => [Chunk.Unknown({ origin: Origin.Variable({ name, origins }), certain: true, many: false })];
                        return Binding.$match(from.get(name), { Known: ({ value }) => [quote(value)], Unset: () => [quote(prefix)], Listed: () => unknown(HashSet.empty()), Unknown: ({ origins }) => unknown(origins) });
                    };
                    const tilde = Match.value({
                        tilde: prefix !== '' && site.tilde && !quoted && (at === 0 || (colons && Option.exists(Array.get(items, at - 1), (before) => before.type === 'Lit' && /(?::|^[A-Za-z_]\w*=)$/u.test(before.value)))),
                        open: rest === '' && Option.isSome(following),
                        zsh: dialect.zsh,
                        slashed: Option.exists(following, (after) => (after.type === 'SglQuoted' && !after.dollar && after.value.startsWith('/')) || (after.type === 'DblQuoted' && Option.exists(Array.head(after.parts), (inner) => inner.type === 'Lit' && inner.value.startsWith('/')))),
                        user,
                    }).pipe(
                        Match.when({ tilde: false }, () => Option.none()),
                        Match.when({ open: true, zsh: false }, () => Option.none()),
                        Match.when({ open: true, slashed: false }, () => Option.some(user).pipe(home, Option.some)),
                        Match.when({ user: '' }, () => from.text('HOME').pipe(Option.match({ onNone: () => home(Option.none()), onSome: (value) => [quote(value)] }), Option.some)),
                        Match.when({ user: '+' }, () => Option.some(stacked('PWD'))),
                        Match.when({ user: '-' }, () => Option.some(stacked('OLDPWD'))),
                        Match.when({ user: (name: string) => /^[+-](?!\d+$)/u.test(name) }, () => Option.some([quote(prefix)])),
                        Match.orElse(() => Option.some(user).pipe(home, Option.some)),
                    );
                    const literal = Option.match(tilde, { onNone: () => text, onSome: () => rest });
                    return [
                        from,
                        [
                            ...Option.getOrElse(tilde, Array.empty<Chunk>),
                            ...Match.value({ empty: String.isEmpty(literal), heredoc: site.heredoc, quoted }).pipe(
                                Match.when({ empty: true }, () => []),
                                Match.when({ heredoc: Option.contains(true) }, () => [quote(literal.replaceAll(/\\(?:\n|(?<escaped>[$`\\]))/gu, '$<escaped>'), secret)]),
                                Match.when({ heredoc: Option.isSome }, () => [quote(literal, secret)]),
                                Match.when({ quoted: true }, () => [quote(literal.replaceAll(/\\(?:\n|(?<escaped>[$`"\\]))/gu, '$<escaped>'), secret)]),
                                Match.orElse(() =>
                                    literal
                                        .matchAll(/\\(?<escaped>[\s\S])|(?<plain>[^\\]+)|\\$/gu)
                                        .flatMap(({ groups: { escaped = '\\', plain } = {} }: RegExpExecArray) =>
                                            UndefinedOr.match(plain, {
                                                onUndefined: () => Boolean.match(escaped === '\n', { onTrue: Array.empty, onFalse: () => [quote(escaped, secret)] }),
                                                onDefined: (held) => [Chunk.Text({ text: held, quoted: false, split: frame.result && splits(frame), glob: Option.isSome(site.glob), secret })],
                                            }),
                                        )
                                        .toArray(),
                                ),
                            ),
                        ],
                    ];
                },
                SglQuoted: ({ value, dollar }): Step => [
                    from,
                    [
                        Match.value({ quoted, dollar }).pipe(
                            Match.when({ quoted: true }, () => quote(`${Boolean.match(dollar, { onTrue: () => '$', onFalse: () => '' })}'${value}'`, secret)),
                            Match.when({ dollar: true }, () =>
                                pipe(
                                    Option.all(
                                        value
                                            .matchAll(/\\(?:c(?<caret>[\s\S])|C-(?<chord>[\s\S])|M-(?<meta>[\s\S])|x(?<hex>[\da-fA-F]{1,2})|(?<point>[uU][\da-fA-F]+)|(?<octal>[0-7]{1,3})|(?<other>[\s\S]))|(?<plain>[^\\]+|\\$)/gu)
                                            .flatMap(({ groups = {} }) => Record.toEntries(Record.filter(groups, Predicate.isNotUndefined)))
                                            .map(([form, held]) => Option.flatMap(Record.get(ansi, form), Function.apply({ held, dialect }))),
                                    ),
                                    Option.map(Array.join('')),
                                    Option.map((bytes) => Option.liftThrowable(decodeURIComponent)(Boolean.match(dialect.zsh, { onTrue: () => bytes, onFalse: () => Option.match(String.indexOf(bytes, '%00'), { onNone: () => bytes, onSome: (nul) => bytes.slice(0, nul) }) }))),
                                    Option.match({
                                        onNone: () => Chunk.Refusal({ origin: Origin.Bytes(), certain: true }),
                                        onSome: Option.match({ onNone: () => Chunk.Unknown({ origin: Origin.Bytes(), certain: true, many: false }), onSome: (decoded) => quote(decoded, secret) }),
                                    }),
                                ),
                            ),
                            Match.orElse(() => quote(value, secret)),
                        ),
                    ],
                ],
                DblQuoted: (double): Step => Array.match(double.parts, { onEmpty: (): Step => [from, [quote('')]], onNonEmpty: (inner) => expandParts(inner, from, { ...frame, quoted: true }) }),
                ParamExp: (exp): Step => {
                    const letters = [...exp.modifiers.map(({ value }) => value), ...(trails[at] ?? [])];
                    const written = exp.flags?.value ?? '';
                    const [looked, found] = look(exp, from, frame);
                    const carry = Option.reduceCompact(
                        [
                            Option.map(Option.fromNullOr(exp.exp), ({ op }) => operators[op](exp, frame, Array.isReadonlyArrayEmpty(letters) && written === '' && !exp.length && exp.slice === null && exp.repl === null)),
                            Option.map(Option.fromNullOr(exp.slice), ({ offset, length }) => (held: Carry): Carry => {
                                const [bounded, edges] = Array.mapAccum([offset, ...Array.fromNullishOr(length)], held.scope, (reached, edge) => calculate(edge, reached, frame));
                                return { ...held, scope: bounded, value: held.value.slice(edges, held.scope.name, dialect) };
                            }),
                            Option.map(Option.fromNullOr(exp.repl), (repl) => (held: Carry): Carry => {
                                const anchor = pipe(
                                    Array.head(repl.orig?.parts ?? []),
                                    Option.filter((first): first is Lit => first.type === 'Lit' && (dialect.zsh || !repl.all)),
                                    Option.map(({ value }) => value.charAt(0)),
                                    Option.filter((mark) => mark === '#' || mark === '%'),
                                );
                                const [searched, pattern] = expandPattern(
                                    repl.orig?.parts.map((piece, index) => Option.liftPredicate(piece, (lead): lead is Lit => index === 0 && lead.type === 'Lit' && Option.isSome(anchor)).pipe(Option.match({ onNone: () => piece, onSome: (lit) => ({ ...lit, value: lit.value.slice(1) }) }))),
                                    held,
                                    frame,
                                );
                                const [replaced, replacement] = expandWord(repl.with, searched.scope, frame);
                                const value = searched.value.refuse(...replacement.filter(Chunk.$is('Refusal')));
                                return {
                                    ...searched,
                                    scope: replaced,
                                    value: Option.match(pattern, {
                                        onNone: () => value.obscure(),
                                        onSome: (field) =>
                                            value.replace(field, Option.firstSomeOf([anchor, Option.liftPredicate('/' as const, () => repl.all)]), (match) =>
                                                spell(replacement, (chunk) => Boolean.match(dialect.options.patsub && !chunk.quoted, { onTrue: () => chunk.text.replaceAll('&', match), onFalse: () => chunk.text })),
                                            ),
                                    }),
                                };
                            }),
                        ],
                        { value: Boolean.match(exp.isSet, { onTrue: () => found.exists(), onFalse: () => found }), scope: looked, splice: Option.none<readonly Chunk[]>() },
                        (held, stage) => stage(held),
                    );
                    const render = (parameter: Parameter): readonly Chunk[] => {
                        const strict = dialect.options.nounset;
                        return Match.valueTags(parameter.content, {
                            Unset: () => [...Boolean.match(strict, { onTrue: () => [Chunk.Refusal({ origin: parameter.origin, certain: true })], onFalse: Array.empty }), ...Boolean.match(quoted || site.single, { onTrue: () => [emit('', frame, exp)], onFalse: Array.empty })],
                            Scalar: ({ text }) => [emit(text, frame, exp)],
                            List: ({ items: values, spread }) => {
                                const joined = (write: (value: string) => Chunk) =>
                                    Option.liftPredicate(' ', () => spread && site.single && dialect.variant === LangVariant.LangBash).pipe(
                                        Option.orElse(() => separators(carry.scope).pipe(Option.map((ifs) => Option.getOrElse(Iterable.head(ifs), () => '')))),
                                        Option.match({ onNone: () => Chunk.Unknown({ origin: Origin.Variable({ name: 'IFS', origins: HashSet.empty() }), certain: true, many: false }), onSome: (between) => write(values.join(between)) }),
                                    );
                                return Match.value({ single: site.single, quoted, spread, empty: Array.isReadonlyArrayEmpty(values) }).pipe(
                                    Match.when({ single: true }, () => [joined((value) => emit(value, frame, exp))]),
                                    Match.when({ quoted: true, spread: true }, () => [Chunk.Items({ items: values, spread })]),
                                    Match.when({ quoted: true, empty: false }, () => [joined((value) => Chunk.Items({ items: [value], spread }))]),
                                    Match.when({ quoted: true }, () => [joined((value) => emit(value, frame, exp))]),
                                    Match.orElse(() =>
                                        Array.intersperse(
                                            values.map((value): Chunk => emit(value, frame, exp)),
                                            Chunk.Break({ split: splits(frame, exp) }),
                                        ),
                                    ),
                                );
                            },
                            Unknown: ({ origin, many }) => [...Boolean.match(strict, { onTrue: () => [Chunk.Refusal({ origin, certain: false })], onFalse: Array.empty }), Boolean.match(many, { onTrue: () => Chunk.Unknown({ origin, certain: false, many: !site.single }), onFalse: () => obscure(origin, frame, exp) })],
                        });
                    };
                    const modified = letters.reduce((held, letter) => held.modify(letter, carry.scope.text('PWD')), carry.value);
                    return [
                        carry.scope,
                        [
                            ...carry.value.refusals.map(Chunk.Refusal),
                            ...Boolean.match(exp.length, { onTrue: () => modified.measure(), onFalse: () => modified })
                                .flag(written, quoted)
                                .pipe(
                                    Option.filter(Function.constant(!(exp.width || exp.rcExpand === 1 || exp.subscripts.length > 0 || (exp.names !== ParNamesOperator.None && !exp.excl)))),
                                    Option.match({ onNone: () => render(carry.value.obscure({ many: true })), onSome: (final) => Option.getOrElse(carry.splice, () => render(final)) }),
                                ),
                        ],
                    ];
                },
                CmdSubst: (node): Step => [from, [obscure(substituted(node), frame)]],
                ProcSubst: (node): Step => [from, [Chunk.Unknown({ origin: substituted(node), certain: true, many: false })]],
                ArithmExp: ({ x }): Step =>
                    Tuple.evolve(calculate(x, from, frame), [
                        undefined,
                        Integer.$match({
                            Known: ({ value }) => [emit(`${value}`, frame)],
                            Unknown: () => [Chunk.Refusal({ origin: Origin.Arithmetic(), certain: false }), obscure(Origin.Arithmetic(), frame)],
                            Refused: () => [Chunk.Refusal({ origin: Origin.Arithmetic(), certain: true })],
                        }),
                    ]),
                ExtGlob: ({ pattern }): Step => [from, [Chunk.Unknown({ origin: Origin.Glob({ text: pattern?.value ?? '' }), certain: false, many: !site.single && Option.isSome(site.glob) })]],
                BraceExp: (): Step => [from, [Chunk.Unknown({ origin: Origin.Braces(), certain: false, many: true })]],
            }),
        );
    });
    return [next, chunks.flat()];
};
const expandWord = (word: Word | null | undefined, scope: Scope, frame: Frame): Step => expandParts(word?.parts ?? [], scope, { ...frame, quoted: false, result: false });

// --- [FIELDS]

const blank: Draft = { segments: [], certain: false };
const emptySplit: Splitting = { fields: Array.empty<Draft>(), current: blank, edge: 'Start', exact: true };
const scatters = (segment: Segment | undefined) => segment?._tag === 'Unknown' && segment.many;
const append =
    (segment: Segment) =>
    (state: Splitting): Splitting => {
        const { segments, certain } = state.current;
        const sure = segment._tag === 'Text' || segment.certain;
        const { closed, current } = Match.value({ many: scatters(segment), open: Array.isReadonlyArrayNonEmpty(segments), after: scatters(segments.at(-1)) }).pipe(
            Match.when({ many: true, open: true }, () => ({ closed: [{ segments: [...segments, segment], certain: true }], current: { segments: [segment], certain: sure } })),
            Match.when({ many: false, after: true }, () => ({ closed: [state.current], current: { segments: [...segments, segment], certain: sure } })),
            Match.orElse(() => ({ closed: [], current: { segments: [...segments, segment], certain: certain || sure } })),
        );
        return { ...state, fields: [...state.fields, ...closed], current, edge: 'Field', exact: state.exact && !scatters(segment) };
    };
const end =
    (space: boolean, nulls = true) =>
    (state: Splitting): Splitting =>
        Match.value({ edge: state.edge, space }).pipe(
            Match.withReturnType<Splitting>(),
            Match.when({ edge: 'Field' }, () => ({
                fields: [...state.fields, ...Boolean.match(nulls || Array.isReadonlyArrayNonEmpty(state.current.segments), { onTrue: () => [state.current], onFalse: Array.empty })],
                current: blank,
                edge: Boolean.match(space, { onTrue: () => 'Closed', onFalse: () => 'Start' }),
                exact: state.exact && state.current.certain,
            })),
            Match.when({ space: false }, () => ({ ...state, edge: 'Start' })),
            Match.when({ edge: 'Closed' }, () => state),
            Match.orElse(() => ({ ...state, edge: 'Separated' })),
        );
const push = (state: Splitting): Splitting => ({ ...state, fields: [...state.fields, { ...state.current, certain: true }], current: blank, edge: 'Start' });
const delimit = (state: Splitting): Splitting => ({ ...Boolean.match(state.edge === 'Closed', { onTrue: () => state, onFalse: () => push(state) }), edge: 'Separated' });
const gather = (chunks: readonly Chunk[]): Draft => ({ segments: chunks.filter((chunk): chunk is Segment => chunk._tag === 'Unknown' || (chunk._tag === 'Text' && chunk.text !== '')), certain: true });
// --- [COMPOSITION] ---------------------------------------------------------------------

const quotes = (part: WordPart) => (part.type === 'SglQuoted' && !part.dollar && part.value === '') || (part.type === 'DblQuoted' && Array.isReadonlyArrayEmpty(part.parts));
const positional = (part: WordPart): boolean => (part.type === 'ParamExp' && part.param?.value === '@') || (part.type === 'DblQuoted' && Option.exists(Array.last(part.parts), positional));
const only = (expansion: Expansion): Option.Option<Field> => Expansion.$match(expansion, { Refused: () => Option.none(), Expanded: ({ fields }) => Option.map(Option.liftPredicate(fields, Predicate.isTupleOf(1)), Array.headNonEmpty) });
const text = (expansion: Expansion): Option.Option<string> => Expansion.$match(expansion, { Refused: () => Option.none(), Expanded: (held) => only(held).pipe(Option.filter(Function.constant(held.exact)), Option.flatMap(Struct.get('text'))) });
const binding = (expansion: Expansion): Binding =>
    Expansion.$match(expansion, {
        Refused: ({ origin }) => Binding.Unknown({ origins: HashSet.make(origin) }),
        Expanded: (held) =>
            Binding.from(
                text(held),
                Iterable.appendAll(
                    Iterable.flatMap(held.fields, (field) => field.origins),
                    held.refusals,
                ),
            ),
    });
const matches =
    (expansion: Expansion) =>
    (candidate: string): Option.Option<boolean> =>
        Option.flatMap(only(expansion), (field) => field.matches(candidate));
const expand = (
    word: Word,
    dialect: Dialect,
    {
        scope = Scope.empty(dialect),
        braces = Option.none,
        role = 'Argument',
        secret = Function.constFalse,
    }: {
        readonly scope?: Scope;
        readonly braces?: Braces['split'];
        readonly role?: keyof typeof place;
        readonly secret?: Frame['secret'];
    } = {},
): { readonly expansion: Expansion; readonly scope: Scope } => {
    const site = place[role](dialect);
    const frame: Frame = { dialect, site, quoted: Option.isSome(site.heredoc), result: false, secret };
    const kept = dialect.zsh && Option.exists(braces(word), ({ parts }) => parts.some((part) => part.type === 'BraceExp'));
    const opaque = { fields: [Field.unknown(Origin.Braces())], exact: false };
    return Option.match(Boolean.match(site.braces, { onTrue: () => alternate(Option.getOrElse(braces(word), () => word).parts, { dialect, split: braces }, choose), onFalse: () => Option.some([word.parts]) }), {
        onNone: () => ({ expansion: Expansion.Expanded({ ...opaque, refusals: [] }), scope }),
        onSome: (alternatives) => {
            const [next, words] = Array.mapAccum(alternatives, scope, (from, parts) => {
                const [to, chunks] = expandParts(parts, from, frame);
                const made = Boolean.match(site.single, {
                    onTrue: () => ({ fields: [gather(chunks)], exact: true }),
                    onFalse: (): Pick<Splitting, 'fields' | 'exact'> => {
                        const ifs = separators(to);
                        const breaks = Option.map(ifs, (by) => {
                            const [white, hard] = Array.partition(
                                [...by],
                                Filter.fromPredicate((character) => spaces.includes(character)),
                            ).map((characters) => characters.map(RegExp.escape).join(''));
                            return new RegExp(`(?<space>[${white ?? ''}]+)|(?<delimiter>[${hard ?? ''}])|[^${white ?? ''}${hard ?? ''}]+`, 'gu');
                        });
                        const glue = Option.match(ifs, { onNone: () => Option.some(' '), onSome: Iterable.head });
                        const read = (chunk: Chunk, at: { readonly literal: boolean; readonly hard: boolean }): readonly ((state: Splitting) => Splitting)[] =>
                            Chunk.$match(chunk, {
                                Break: (broken) =>
                                    Boolean.match(at.hard, {
                                        onTrue: () => [delimit],
                                        onFalse: () =>
                                            glue.pipe(
                                                Option.filter(Function.constant(broken.split && dialect.supports('ifsJoin'))),
                                                Option.match({ onNone: () => [end(true, dialect.supports('leadingNulls'))], onSome: (between) => read(Chunk.Text({ text: between, quoted: false, split: true, glob: false, secret: false }), at) }),
                                            ),
                                    }),
                                Items: ({ items, spread }) =>
                                    Boolean.match(spread && !dialect.supports('listNulls'), {
                                        onTrue: () =>
                                            Array.intersperse(
                                                items.map((item) => Boolean.match(String.isEmpty(item), { onTrue: Array.empty, onFalse: () => [append(quote(item))] })),
                                                [push],
                                            ).flat(),
                                        onFalse: () =>
                                            Array.intersperse(
                                                items.map((item) => append(quote(item))),
                                                end(false),
                                            ),
                                    }),
                                Refusal: () => [],
                                Unknown: (unknown) => [append(unknown)],
                                Text: (literal) =>
                                    breaks.pipe(
                                        Option.filter(() => literal.split && literal.text !== ''),
                                        Option.match({
                                            onSome: (pattern) =>
                                                literal.text
                                                    .matchAll(pattern)
                                                    .flatMap(([piece, space, delimiter]) =>
                                                        Match.value({ space, delimiter }).pipe(
                                                            Match.when({ space: Match.string }, (found) => Boolean.match(at.hard, { onTrue: () => Array.replicate(delimit, found.space.length), onFalse: () => [end(true, dialect.supports('leadingNulls'))] })),
                                                            Match.when({ delimiter: Match.string }, () => [delimit]),
                                                            Match.orElse(() => [append({ ...literal, text: piece })]),
                                                        ),
                                                    )
                                                    .toArray(),
                                            onNone: () =>
                                                Match.value({ split: literal.split, empty: literal.text === '', quoted: literal.quoted }).pipe(
                                                    Match.when({ split: false, empty: true, quoted: true }, () => [
                                                        (state: Splitting): Splitting =>
                                                            Match.value({ edge: state.edge, literal: at.literal }).pipe(
                                                                Match.when({ edge: Match.is('Field', 'Start') }, () => dialect.supports('leadingNulls')),
                                                                Match.when({ literal: true }, () => dialect.supports('nulls')),
                                                                Match.orElse(() => dialect.supports('expandedNulls')),
                                                                Boolean.match({ onTrue: (): Splitting => ({ ...state, current: { ...state.current, certain: true }, edge: 'Field' }), onFalse: () => state }),
                                                            ),
                                                    ]),
                                                    Match.when({ empty: true }, () => []),
                                                    Match.when({ split: false }, () => [append(literal)]),
                                                    Match.orElse(() => [append(Chunk.Unknown({ origin: Origin.Variable({ name: 'IFS', origins: HashSet.empty() }), certain: false, many: true }))]),
                                                ),
                                        }),
                                    ),
                            });
                        const [region, steps] = Array.mapAccum(chunks, { open: false, listed: false, hard: false, joined: false }, (held, chunk, at) => {
                            const lone = Chunk.$is('Items')(chunk) && chunk.items.length === 1 && chunk.items[0] === '';
                            const regional = chunk._tag === 'Break' || (chunk._tag === 'Text' && chunk.split);
                            const starts = regional && chunk._tag === 'Text' && !held.joined;
                            const hard = regional && Boolean.match(starts, { onTrue: () => held.listed && !dialect.supports('listSpaces'), onFalse: () => held.hard });
                            return [
                                {
                                    open: lone || (held.open && (chunk._tag === 'Refusal' || (chunk._tag === 'Text' && chunk.text === ''))),
                                    listed: Match.value(chunk).pipe(
                                        Match.when({ _tag: 'Items', spread: true }, ({ items }) => Array.isReadonlyArrayNonEmpty(items)),
                                        Match.orElse(() => held.listed && !starts),
                                    ),
                                    hard,
                                    joined: chunk._tag === 'Break',
                                },
                                Boolean.match(held.open && lone && !dialect.supports('adjacentNulls'), {
                                    onTrue: () => [append(Chunk.Unknown({ origin: Origin.Bytes(), certain: true, many: false }))],
                                    onFalse: () => read(chunk, { literal: at === chunks.length - 1 && Option.exists(Array.last(parts), quotes) && !Option.exists(Array.findLast(parts, Predicate.not(quotes)), positional), hard }),
                                }),
                            ] as const;
                        });
                        const last = steps.flat().reduce((state, step) => step(state), emptySplit);
                        const open = last.edge === 'Field';
                        const fields = [...last.fields, ...Option.toArray(Option.liftPredicate(last.current, () => open).pipe(Option.orElse(() => Option.liftPredicate({ ...last.current, certain: true }, () => region.listed && !dialect.supports('listNulls')))))];
                        return {
                            fields: Boolean.match(Array.isReadonlyArrayEmpty(fields) && chunks.every((chunk) => chunk._tag === 'Refusal' || (chunk._tag === 'Text' && chunk.text === '')) && chunks.some((chunk) => chunk._tag === 'Text' && chunk.quoted), {
                                onTrue: () => [{ ...blank, certain: true }],
                                onFalse: () => fields,
                            }),
                            exact: last.exact && (!open || last.current.certain),
                        };
                    },
                });
                const equated = made.fields.map((draft): readonly [Draft, readonly Chunk[]] => {
                    const written = Array.dropWhile(draft.segments, Predicate.not(Chunk.$is('Text')));
                    return Array.head(written).pipe(
                        Option.filter((segment) => dialect.options.equals && !site.single && segment._tag === 'Text' && segment.glob && !segment.quoted && segment.text.startsWith('=') && (segment.text.length > 1 || written.length > 1)),
                        Option.match({
                            onNone: (): readonly [Draft, readonly Chunk[]] => [draft, []],
                            onSome: () => {
                                const origin = Origin.Command({
                                    name: spell(written).pipe(
                                        Option.filter(() => !written.some((segment) => segment._tag === 'Text' && segment.secret)),
                                        Option.map((whole) => whole.slice(1)),
                                    ),
                                });
                                return [{ segments: [Chunk.Unknown({ origin, certain: true, many: false })], certain: draft.certain }, [Chunk.Refusal({ origin, certain: false })]];
                            },
                        }),
                    );
                });
                return [to, { exact: made.exact, fields: Boolean.match(kept && Array.isReadonlyArrayEmpty(equated), { onTrue: () => [{ ...blank, certain: true }], onFalse: () => equated.map(([draft]) => draft) }), chunks: [...chunks, ...equated.flatMap(([, refusals]) => refusals)] }] as const;
            });
            const fields = words.flatMap((made) => made.fields.map((draft) => Field.fromSegments(draft.segments, dialect, site.glob)));
            const exact = words.every((made) => made.exact) && !fields.some(Struct.get('isPathGlob'));
            const refusals = [...words.flatMap(({ chunks }) => chunks.filter(Chunk.$is('Refusal'))), ...Array.filterMap(fields, Filter.fromPredicateOption(Struct.get('refusedGlob'))).map((origin) => ({ origin, certain: false }))];
            return {
                expansion: Array.findFirst(refusals, Struct.get('certain')).pipe(
                    Option.map(Struct.get('origin')),
                    Option.orElse(() => Option.liftPredicate(Origin.Ambiguous(), () => site.sole && exact && fields.length !== 1)),
                    Option.match({
                        onNone: () =>
                            Expansion.Expanded({
                                ...Boolean.match(kept && words.some(({ chunks }) => chunks.some((chunk) => Chunk.$is('Break')(chunk) || (Chunk.$is('Items')(chunk) && chunk.items.length > 1))), { onTrue: () => opaque, onFalse: () => ({ fields, exact }) }),
                                refusals: [...refusals.map(({ origin }) => origin), ...Boolean.match(site.sole && !exact, { onTrue: () => [Origin.Ambiguous()], onFalse: Array.empty })],
                            }),
                        onSome: (origin) => Expansion.Refused({ origin }),
                    }),
                ),
                scope: next,
            };
        },
    });
};
const { Expanded, Refused, $is, $match } = Data.taggedEnum<Expansion>();
const Expansion = { Expanded, Refused, $is, $match, expand, text, binding, matches };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Expansion };
