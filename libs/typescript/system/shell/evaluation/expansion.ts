import { Array, Boolean, Data, Filter, Function, HashMap, HashSet, Iterable, Match, Option, pipe, Predicate, Record, Struct } from 'effect';
import { type ArithmExpr, type DblQuoted, LangVariant, type Lit, type ParamExp, ParExpOperator, ParNamesOperator, type SglQuoted, type Word, type WordPart } from 'sh-syntax';
import { Integer } from '#/evaluation/arithmetic';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Role = 'Argument' | 'Assignment' | 'Heredoc' | 'VerbatimHeredoc' | 'Pattern' | 'Operand' | 'Redirect';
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

const place = (role: Role, { options, variant }: Dialect): Site => {
    const single: Site = { braces: false, split: false, single: true, sole: false, tilde: true, colons: false, named: false, heredoc: Option.none(), glob: Option.none() };
    return Match.value(role).pipe(
        Match.when('Argument', (): Site => ({ ...single, braces: options.braceexpand, split: true, single: false, named: variant === LangVariant.LangBash && !options.posix, glob: Option.some('Paths') })),
        Match.when('Redirect', (): Site => ({ ...single, braces: options.braceexpand, split: !options.posix, single: false, sole: !options.multios, glob: options.posix ? Option.none() : Option.some('Paths') })),
        Match.when('Assignment', () => ({ ...single, colons: true })),
        Match.when('Pattern', (): Site => ({ ...single, glob: Option.some('Strings') })),
        Match.when('Operand', () => single),
        Match.when('Heredoc', () => ({ ...single, tilde: false, heredoc: Option.some(true) })),
        Match.when('VerbatimHeredoc', () => ({ ...single, tilde: false, heredoc: Option.some(false) })),
        Match.exhaustive,
    );
};
const quote = (text: string, secret = false) => Chunk.Text({ text, quoted: true, split: false, glob: false, secret });
const splits = ({ site, dialect }: Frame, exp?: ParamExp) => site.split && (exp?.split === 1 || (dialect.options.wordsplit && exp?.split !== 2));
const emit = (text: string, frame: Frame, exp?: ParamExp) => {
    const globs = Option.isSome(frame.site.glob) && (exp?.globSubst === 1 || (frame.dialect.options.globsubst && exp?.globSubst !== 2));
    return Chunk.Text({ text, quoted: frame.quoted, split: !frame.quoted && splits(frame, exp), glob: !frame.quoted && globs, secret: false });
};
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
            return Option.flatMap(Option.all(brace.elems.map(({ parts }) => (parts.length === 1 && parts[0]?.type === 'Lit' ? Option.some(parts[0].value) : Option.none()))), ([start = '', end = '', step]) => {
                const width = dialect.supports('padding') && [start, end].some((text) => /^[-+]?0\d/u.test(text)) ? Math.max(start.length, end.length) : 0;
                const kinds = [
                    { fits: integral.test(start) && integral.test(end), read: Number, write: (value: number) => (value < 0 ? `-${`${-value}`.padStart(Math.max(width - 1, 0), '0')}` : `${value}`.padStart(width, '0')) },
                    { fits: [...start].length === 1 && [...end].length === 1 && (step === undefined || !dialect.zsh), read: (text: string) => text.codePointAt(0) ?? 0, write: (code: number) => (code === 0x5c && !dialect.zsh ? '' : String.fromCodePoint(code)) },
                ];
                const by = step === undefined ? Option.some(1) : Option.liftPredicate(Number(step), () => integral.test(step) && dialect.supports('steps'));
                const written = Option.match(Option.all([Array.findFirst(kinds, ({ fits }) => fits), by]), {
                    onNone: () => Option.some([`{${[start, end, ...Array.fromNullishOr(step)].join('..')}}`]),
                    onSome: ([{ read, write }, stride]) => {
                        const [from, to, gap] = [read(start), read(end), Math.abs(stride) || 1];
                        const count = Math.floor(Math.abs(to - from) / gap) + 1;
                        return Option.match(
                            Option.liftPredicate(count, () => count <= limit && [from, to, stride].every(Number.isSafeInteger)),
                            {
                                onNone: Option.none,
                                onSome: (size) => {
                                    const values = Array.makeBy(size, (index) => write(from + Math.sign(to - from || 1) * index * gap));
                                    return Option.some(dialect.zsh && stride < 0 ? values.toReversed() : values);
                                },
                            },
                        );
                    },
                });
                return written.pipe(
                    Option.filter(() => !(dialect.zsh && step === '0' && dialect.supports('steps'))),
                    Option.map(Array.map((value): readonly SglQuoted[] => [{ type: 'SglQuoted', start: brace.start, end: brace.end, left: brace.lbrace, right: brace.rbrace, dollar: false, value }])),
                );
            });
        }),
        Match.when({ type: 'BraceExp' }, ({ elems }) => Option.map(Option.all(elems.map(({ parts }) => alternate(parts, braces, choose))), Array.flatten)),
        Match.when({ type: 'Lit', value: (value: string) => braces.dialect.options.braceccl && /\{[^{},]+\}/u.test(value) }, () => Option.none()),
        Match.when({ type: 'DblQuoted' }, (quoted) => {
            const split = braces.dialect.exposed([quoted]).filter((exposed) => Option.isSome(braces.split(exposed.quoted)));
            const opaque = split.some((exposed) => exposed.within === 'CmdSubst' || exposed.quoted.parts.some((inner) => inner.type === 'Lit' && inner.value.includes("'")));
            return Match.value({ split: Array.isReadonlyArrayNonEmpty(split), opaque }).pipe(
                Match.when({ opaque: true }, () => Option.none()),
                Match.when({ split: true }, () =>
                    Option.map(
                        alternate(quoted.parts, braces, unfold),
                        Array.map((parts) => [{ ...quoted, parts: [...parts] }]),
                    ),
                ),
                Match.orElse(() => Option.some([[quoted]])),
            );
        }),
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
        Match.when({ type: 'ParamExp' }, (exp) => {
            const slots = Option.filter(Option.all([reword(exp.exp?.word ?? null, braces), reword(exp.repl?.orig ?? null, braces), reword(exp.repl?.with ?? null, braces)]), (lists) => lists.reduce((size, { length }) => size * length, 1) <= limit);
            return Option.map(slots, ([words, origs, withs]) => Array.cartesianWith(Array.cartesian(words, origs), withs, ([word, orig], replaced) => [{ ...exp, exp: exp.exp && { ...exp.exp, word }, repl: exp.repl && { ...exp.repl, orig, with: replaced } }]));
        }),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const reword = (word: Word | null, braces: Braces): Option.Option<readonly (Word | null)[]> =>
    word === null
        ? Option.some([null])
        : Option.map(
              alternate(word.parts, braces, unfold),
              Array.map((parts) => ({ ...word, parts: [...parts] })),
          );
const alternate = (parts: readonly WordPart[], braces: Braces, pick: (part: WordPart, braces: Braces) => Alternatives): Alternatives =>
    parts.reduce<Alternatives>(
        (prefixes, part) => Option.flatMap(Option.all([prefixes, pick(part, braces)]), ([heads, tails]) => (heads.length * tails.length > limit ? Option.none() : Option.some(Array.cartesianWith(heads, tails, (head: readonly WordPart[], tail: readonly WordPart[]) => Array.appendAll(head, tail))))),
        Option.some([[]]),
    );

// --- [PARAMETERS]

const spreads: Record.ReadonlyRecord<string, boolean> = { '@': true, '*': false };
const calculate = (expression: ArithmExpr | null, scope: Scope, frame: Frame) =>
    Integer.evaluate(expression, scope, {
        dialect: frame.dialect,
        text: (word, from) => {
            const [next, chunks] = expandWord(word, from, frame);
            return [next, spell(chunks)];
        },
    });
const look = (exp: ParamExp, scope: Scope, frame: Frame): readonly [Scope, Parameter] => {
    const direct = Parameter.read(exp.param?.value ?? '', scope);
    const base = Match.value({ nested: exp.nestedParam, excl: exp.excl, shaped: exp.names !== ParNamesOperator.None || exp.index !== null }).pipe(
        Match.when({ nested: { type: 'ParamExp' } }, ({ nested }) => direct.adopt(look(nested, scope, frame)[1])),
        Match.when({ nested: Match.defined }, () => direct.obscure(false, Origin.Substitution({ programs: [] }))),
        Match.when({ excl: true, shaped: true }, () => direct.obscure(true)),
        Match.when({ excl: true }, () => direct.refer(scope)),
        Match.orElse(() => direct),
    );
    const written = exp.index?.type === 'Word' && exp.index.parts.length === 1 && exp.index.parts[0]?.type === 'Lit' ? exp.index.parts[0].value : '';
    return Option.match(Option.fromNullOr(exp.index), {
        onNone: () => [scope, direct.named && !frame.dialect.zsh ? base.first() : base],
        onSome: (index) =>
            Option.match(Record.get(spreads, written), {
                onSome: (spread) => [scope, base.spread(spread)],
                onNone: () => {
                    const [next, position] = calculate(index, scope, frame);
                    return [next, base.index(position, frame.dialect.zsh, frame.dialect.options.ksharrays ? 0 : 1)];
                },
            }),
    });
};
const expandPattern = (pattern: readonly WordPart[] | undefined, carry: Carry, frame: Frame): readonly [Carry, Option.Option<Field>] =>
    Option.match(Option.fromUndefinedOr(pattern), {
        onNone: () => [carry, Option.none()],
        onSome: (parts) => {
            const within = { ...frame, site: place('Pattern', frame.dialect), quoted: false, result: false };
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
        const [next, chunks] = Option.match(Option.fromNullishOr(given ? exp.exp?.word : null), { onNone: (): Step => [scope, []], onSome: ({ parts }) => expandParts(parts, scope, { ...frame, result: true }) });
        const read = value.refuse(...chunks.filter(Chunk.$is('Refusal')));
        const whole = !frame.quoted && splits(frame, exp) ? read.obscure(true) : read.set(spell(chunks));
        const emptyChunk = given ? Chunk.Text({ text: '', quoted: frame.quoted, split: false, glob: false, secret: false }) : emit('', frame, exp);
        const spliced = Array.isReadonlyArrayEmpty(chunks) ? [emptyChunk] : chunks;
        return plain ? { value, scope: next, splice: Option.some(spliced) } : { value: whole, scope: next, splice: Option.none() };
    };
const assign: Operator =
    (exp, frame) =>
    ({ value, scope, splice }) => {
        const [next, chunks] = Option.match(Option.fromNullishOr(exp.exp?.word), { onNone: (): Step => [scope, []], onSome: (word) => expandWord(word, scope, frame) });
        const assignable = value.named && exp.index === null && exp.nestedParam === null;
        const stored = value.refuse(...chunks.filter(Chunk.$is('Refusal')));
        const spelled = spell(chunks);
        return { value: stored.set(assignable ? spelled : Option.none()), scope: assignable ? next.set(exp.param?.value ?? '', Binding.from(spelled, [value.origin])) : next, splice };
    };
const test =
    (colon: boolean, arms: { readonly empty: Operator; readonly full: Operator; readonly unknown?: Operator }): Operator =>
    (exp, frame, plain) =>
    (carry) =>
        Option.match(carry.value.empty(colon), { onNone: () => arms.unknown ?? forget, onSome: (is) => (is ? arms.empty : arms.full) })(exp, frame, plain)(carry);
const remove =
    (prefix: boolean, largest: boolean): Operator =>
    (exp, frame) =>
    (carry) => {
        const [next, pattern] = expandPattern(exp.exp?.word?.parts, carry, frame);
        return Option.match(pattern, { onNone: () => next, onSome: (field) => ({ ...next, value: next.value.remove(field, prefix, largest) }) });
    };
const support =
    (feature: 'casing' | 'transforms', change: (value: Parameter, exp: ParamExp) => Parameter): Operator =>
    (exp, frame) =>
    (carry) => ({ ...carry, value: frame.dialect.supports(feature) ? change(carry.value, exp) : carry.value.obscure().refuse({ origin: Origin.Unsupported(), certain: true }) });
const recase = (change: (text: string) => string) => support('casing', (value, exp) => (exp.exp?.word === null ? value.recase(change) : value.obscure()));
const operators = {
    [ParExpOperator.DefaultUnset]: test(false, { empty: substitute(true), full: keep }),
    [ParExpOperator.DefaultUnsetOrNull]: test(true, { empty: substitute(true), full: keep }),
    [ParExpOperator.AlternateUnset]: test(false, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AlternateUnsetOrNull]: test(true, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AssignUnset]: test(false, { empty: assign, full: keep }),
    [ParExpOperator.AssignUnsetOrNull]: test(true, { empty: assign, full: keep }),
    [ParExpOperator.ErrorUnset]: test(false, { empty: refuse(true), full: keep, unknown: refuse(false) }),
    [ParExpOperator.ErrorUnsetOrNull]: test(true, { empty: refuse(true), full: keep, unknown: refuse(false) }),
    [ParExpOperator.RemSmallPrefix]: remove(true, false),
    [ParExpOperator.RemLargePrefix]: remove(true, true),
    [ParExpOperator.RemSmallSuffix]: remove(false, false),
    [ParExpOperator.RemLargeSuffix]: remove(false, true),
    [ParExpOperator.UpperFirst]: recase((text) => `${text.slice(0, 1).toUpperCase()}${text.slice(1)}`),
    [ParExpOperator.UpperAll]: recase((text) => text.toUpperCase()),
    [ParExpOperator.LowerFirst]: recase((text) => `${text.slice(0, 1).toLowerCase()}${text.slice(1)}`),
    [ParExpOperator.LowerAll]: recase((text) => text.toLowerCase()),
    [ParExpOperator.OtherParamOps]: support('transforms', (value) => value.obscure()),
    [ParExpOperator.MatchEmpty]: forget,
    [ParExpOperator.ArrayExclude]: forget,
    [ParExpOperator.ArrayIntersect]: forget,
} as const satisfies Record<ParExpOperator, Operator>;
// --- [WORDS]

const escapes: Record.ReadonlyRecord<string, string> = { a: '\u0007', b: '\b', e: '\u001B', E: '\u001B', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\', "'": "'", '"': '"', '?': '?' };
const unescape = (escapable: RegExp) => (text: string) => text.replaceAll(escapable, (_, held: string) => (held === '\n' ? '' : held));
const byte = (value: number) => `%${value.toString(16).padStart(2, '0')}`;
const control = (character: string) => byte(character === '?' ? 0x7f : (character.codePointAt(0) ?? 0) & 0x1f);
const ansi: Record.ReadonlyRecord<string, (escape: { readonly held: string; readonly dialect: Dialect }) => Option.Option<string>> = {
    plain: ({ held }) => Option.some(encodeURIComponent(held)),
    caret: ({ held, dialect }) => Option.some(dialect.zsh ? encodeURIComponent(`c${held}`) : control(held)),
    chord: ({ held, dialect }) => Option.some(dialect.zsh ? control(held) : encodeURIComponent(`\\C-${held}`)),
    meta: ({ held, dialect }) => Option.some(dialect.zsh ? byte(0x80 + ((held.codePointAt(0) ?? 0) & 0x7f)) : encodeURIComponent(`\\M-${held}`)),
    hex: ({ held }) => Option.some(byte(Number.parseInt(held, 16))),
    octal: ({ held }) => Option.some(byte(Number.parseInt(held, 8) & 0xff)),
    point: ({ held, dialect }) => {
        const digits = held.slice(1, held.startsWith('u') ? 5 : 9);
        const code = Number.parseInt(digits, 16);
        const rest = encodeURIComponent(held.slice(1 + digits.length));
        const [letter, width] = code < 0x1_00_00 ? ['u', 4] : ['U', 8];
        const encoded = Option.getOrElse(Option.liftThrowable(() => encodeURIComponent(String.fromCodePoint(code)))(), () => '%');
        const escaped = encodeURIComponent(`\\${letter}${code.toString(16).toUpperCase().padStart(width, '0')}`);
        return Match.value({ known: dialect.supports('unicode'), converts: code <= 0x7f || dialect.supports('wide'), narrow: dialect.supports('narrow') }).pipe(
            Match.when({ known: false }, () => Option.some(encodeURIComponent(`\\${held}`))),
            Match.when({ converts: true }, () => Option.some(`${encoded}${rest}`)),
            Match.when({ narrow: true }, () => Option.liftPredicate(`${escaped}${rest}`, () => !dialect.zsh)),
            Match.orElse(() => Option.some('%')),
        );
    },
    other: ({ held, dialect }) =>
        Record.get(escapes, held).pipe(
            Option.getOrElse(() => (dialect.zsh ? held : `\\${held}`)),
            encodeURIComponent,
            Option.some,
        ),
};
const expandParts = (parts: readonly WordPart[], scope: Scope, frame: Frame): Step => {
    const { site, quoted, dialect } = frame;
    const head = Option.filter(Array.head(parts), (part): part is Lit => !quoted && part.type === 'Lit');
    const colons = !quoted && (site.colons || (site.named && Option.exists(head, ({ value }) => Scope.assignment.test(value))));
    const items = colons ? parts.flatMap((part) => (part.type === 'Lit' ? part.value.split(/(?<=:|^[A-Za-z_]\w*=)(?=~)/u).map((value): WordPart => ({ ...part, value })) : [part])) : parts;
    const trails = items.map((part, at) => {
        const next = items[at + 1];
        return dialect.zsh && part.type === 'ParamExp' && part.short && next?.type === 'Lit'
            ? next.value
                  .matchAll(/:(?<letter>[aAcehlPqQrstu&])/guy)
                  .map(([, letter = '']) => letter)
                  .toArray()
            : [];
    });
    const [next, chunks] = Array.mapAccum(items, scope, (from, part, at) => {
        const secret = frame.secret(part);
        const substituted = (node: WordPart) => Origin.Substitution({ programs: from.substitutions.pipe(HashMap.get(node), Option.getOrElse(Array.empty<string>)) });
        return Match.value(part).pipe(
            Match.discriminatorsExhaustive('type')({
                Lit: (lit): Step => {
                    const text = lit.value.slice((trails[at - 1]?.length ?? 0) * 2);
                    const { prefix = '', user = '' } = (colons ? /^(?<prefix>~(?<user>[^/\\:]*))/u : /^(?<prefix>~(?<user>[^/\\]*))/u).exec(text)?.groups ?? {};
                    const rest = text.slice(prefix.length);
                    const following = Array.get(items, at + 1);
                    const home = (of: Option.Option<string>) => [...(dialect.zsh && Option.isSome(of) ? [Chunk.Refusal({ origin: Origin.Home({ user: of }), certain: false })] : []), Chunk.Unknown({ origin: Origin.Home({ user: of }), certain: true, many: false })];
                    const stacked = (name: string) => {
                        const unknown = (origins: HashSet.HashSet<Origin>) => [Chunk.Unknown({ origin: Origin.Variable({ name, origins }), certain: true, many: false })];
                        return Binding.$match(from.get(name), { Known: ({ value }) => [quote(value)], Unset: () => [quote(prefix)], Listed: () => unknown(HashSet.empty()), Unknown: ({ origins }) => unknown(origins) });
                    };
                    const opening = Option.flatMap(
                        following,
                        Match.type<WordPart>().pipe(
                            Match.when({ type: 'SglQuoted', dollar: false }, ({ value }) => Option.some(value)),
                            Match.when({ type: 'DblQuoted' }, (double) =>
                                pipe(
                                    Array.head(double.parts),
                                    Option.filter((inner): inner is Lit => inner.type === 'Lit'),
                                    Option.map(Struct.get('value')),
                                ),
                            ),
                            Match.orElse(() => Option.none<string>()),
                        ),
                    );
                    const tilde = Match.value({
                        tilde: prefix !== '' && site.tilde && !quoted && (at === 0 || (colons && Option.exists(Array.get(items, at - 1), (before) => before.type === 'Lit' && /(?::|^[A-Za-z_]\w*=)$/u.test(before.value)))),
                        open: rest === '' && Option.isSome(following),
                        zsh: dialect.zsh,
                        slashed: Option.exists(opening, (opened) => opened.startsWith('/')),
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
                            ...(literal === ''
                                ? []
                                : Option.match(site.heredoc, {
                                      onNone: () =>
                                          quoted
                                              ? [quote(unescape(/\\(?<escaped>[$`"\\\n])/gu)(literal), secret)]
                                              : literal
                                                    .matchAll(/\\(?<escaped>[\s\S])|(?<plain>[^\\]+)|\\$/gu)
                                                    .flatMap(({ groups = {} }) => {
                                                        const { escaped = '\\', plain } = groups;
                                                        const kept = escaped === '\n' ? [] : [quote(escaped, secret)];
                                                        return plain === undefined ? kept : [Chunk.Text({ text: plain, quoted: false, split: frame.result && splits(frame), glob: Option.isSome(site.glob), secret })];
                                                    })
                                                    .toArray(),
                                      onSome: (expands) => [quote(expands ? unescape(/\\(?<escaped>[$`\\\n])/gu)(literal) : literal, secret)],
                                  })),
                        ],
                    ];
                },
                SglQuoted: ({ value, dollar }): Step => [
                    from,
                    [
                        Match.value({ quoted, dollar }).pipe(
                            Match.when({ quoted: true }, () => quote(`${dollar ? '$' : ''}'${value}'`, secret)),
                            Match.when({ dollar: true }, () =>
                                pipe(
                                    Option.all(
                                        value
                                            .matchAll(/\\(?:c(?<caret>[\s\S])|C-(?<chord>[\s\S])|M-(?<meta>[\s\S])|x(?<hex>[\da-fA-F]{1,2})|(?<point>[uU][\da-fA-F]+)|(?<octal>[0-7]{1,3})|(?<other>[\s\S]))|(?<plain>[^\\]+|\\$)/gu)
                                            .flatMap(({ groups = {} }) => Record.toEntries(Record.filter(groups, Predicate.isNotUndefined)))
                                            .map(([form, held]) => Option.flatMap(Record.get(ansi, form), Function.apply({ held, dialect }))),
                                    ),
                                    Option.map((pieces) => pieces.join('')),
                                    Option.map((bytes) => Option.liftThrowable(decodeURIComponent)(dialect.zsh || !bytes.includes('%00') ? bytes : bytes.slice(0, bytes.indexOf('%00')))),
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
                DblQuoted: (double): Step => (Array.isReadonlyArrayEmpty(double.parts) ? [from, [quote('')]] : expandParts(double.parts, from, { ...frame, quoted: true })),
                ParamExp: (exp): Step => {
                    const letters = [...exp.modifiers.map(({ value }) => value), ...(trails[at] ?? [])];
                    const written = exp.flags?.value ?? '';
                    const plain = Array.isReadonlyArrayEmpty(letters) && written === '' && !exp.length && exp.slice === null && exp.repl === null;
                    const modelled = !(exp.width || exp.rcExpand === 1 || exp.subscripts.length > 0 || (exp.names !== ParNamesOperator.None && !exp.excl));
                    const [looked, found] = look(exp, from, frame);
                    const carry = pipe(
                        { value: exp.isSet ? found.exists() : found, scope: looked, splice: Option.none<readonly Chunk[]>() },
                        exp.exp === null ? Function.identity : operators[exp.exp.op](exp, frame, plain),
                        Option.match(Option.fromNullOr(exp.slice), {
                            onNone: () => Function.identity<Carry>,
                            onSome:
                                ({ offset, length }) =>
                                (held: Carry): Carry => {
                                    const [bounded, edges] = Array.mapAccum([offset, ...Array.fromNullishOr(length)], held.scope, (reached, edge) => calculate(edge, reached, frame));
                                    return { ...held, scope: bounded, value: held.value.slice(edges, dialect.supports('negative'), held.scope.name) };
                                },
                        }),
                        Option.match(Option.fromNullOr(exp.repl), {
                            onNone: () => Function.identity<Carry>,
                            onSome:
                                (repl) =>
                                (held: Carry): Carry => {
                                    const anchor = pipe(
                                        Array.head(repl.orig?.parts ?? []),
                                        Option.filter((first): first is Lit => first.type === 'Lit'),
                                        Option.map(({ value }) => value.charAt(0)),
                                        Option.filter((mark) => (mark === '#' || mark === '%') && (dialect.zsh || !repl.all)),
                                    );
                                    const [searched, pattern] = expandPattern(
                                        repl.orig?.parts.map((piece, index) => (index === 0 && piece.type === 'Lit' && Option.isSome(anchor) ? { ...piece, value: piece.value.slice(1) } : piece)),
                                        held,
                                        frame,
                                    );
                                    const [replaced, replacement] = Option.match(Option.fromNullOr(repl.with), { onNone: (): Step => [searched.scope, []], onSome: (word) => expandWord(word, searched.scope, frame) });
                                    const value = searched.value.refuse(...replacement.filter(Chunk.$is('Refusal')));
                                    return {
                                        ...searched,
                                        scope: replaced,
                                        value: Option.match(pattern, {
                                            onNone: () => value.obscure(),
                                            onSome: (field) => value.replace(field, Option.firstSomeOf([anchor, Option.liftPredicate('/', () => repl.all)]), (match) => spell(replacement, (chunk) => (dialect.options.patsub && !chunk.quoted ? chunk.text.replaceAll('&', match) : chunk.text))),
                                        }),
                                    };
                                },
                        }),
                    );
                    const render = (parameter: Parameter): readonly Chunk[] => {
                        const strict = dialect.options.nounset;
                        return parameter.fold({
                            Unset: () => [...(strict ? [Chunk.Refusal({ origin: parameter.origin, certain: true })] : []), ...(quoted || site.single ? [emit('', frame, exp)] : [])],
                            Scalar: (value) => [emit(value, frame, exp)],
                            List: (values, spread) => {
                                const glue = spread && site.single && dialect.variant === LangVariant.LangBash ? Option.some(' ') : separators(carry.scope).pipe(Option.map((ifs) => [...ifs][0] ?? ''));
                                const joined = (write: (value: string) => Chunk) => Option.match(glue, { onNone: () => Chunk.Unknown({ origin: Origin.Variable({ name: 'IFS', origins: HashSet.empty() }), certain: true, many: false }), onSome: (between) => write(values.join(between)) });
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
                            Unknown: (origin, many) => [...(strict ? [Chunk.Refusal({ origin, certain: false })] : []), many ? Chunk.Unknown({ origin, certain: false, many: !site.single }) : obscure(origin, frame, exp)],
                        });
                    };
                    const modified = letters.reduce((held, letter) => held.modify(letter, carry.scope.text('PWD')), carry.value);
                    const flagged = (exp.length ? modified.measure() : modified).flag(written, quoted);
                    const body = Option.match(modelled ? flagged : Option.none(), {
                        onNone: () => render(carry.value.obscure(true)),
                        onSome: (final) => Option.getOrElse(carry.splice, () => render(final)),
                    });
                    return [carry.scope, [...carry.value.refusals.map(Chunk.Refusal), ...body]];
                },
                CmdSubst: (node): Step => [from, [obscure(substituted(node), frame)]],
                ProcSubst: (node): Step => [from, [Chunk.Unknown({ origin: substituted(node), certain: true, many: false })]],
                ArithmExp: ({ x }): Step => {
                    const [counted, result] = calculate(x, from, frame);
                    return [
                        counted,
                        Integer.$match(result, {
                            Known: ({ value }) => [emit(`${value}`, frame)],
                            Unknown: () => [Chunk.Refusal({ origin: Origin.Arithmetic(), certain: false }), obscure(Origin.Arithmetic(), frame)],
                            Refused: () => [Chunk.Refusal({ origin: Origin.Arithmetic(), certain: true })],
                        }),
                    ];
                },
                ExtGlob: ({ pattern }): Step => [from, [Chunk.Unknown({ origin: Origin.Glob({ text: pattern?.value ?? '' }), certain: false, many: !site.single && Option.isSome(site.glob) })]],
                BraceExp: (): Step => [from, [Chunk.Unknown({ origin: Origin.Braces(), certain: false, many: true })]],
            }),
        );
    });
    return [next, chunks.flat()];
};
const expandWord = (word: Word, scope: Scope, frame: Frame): Step => expandParts(word.parts, scope, { ...frame, quoted: false, result: false });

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
            Match.when({ edge: 'Field' }, () => ({ fields: [...state.fields, ...(nulls || Array.isReadonlyArrayNonEmpty(state.current.segments) ? [state.current] : [])], current: blank, edge: space ? 'Closed' : 'Start', exact: state.exact && state.current.certain })),
            Match.when({ space: false }, () => ({ ...state, edge: 'Start' })),
            Match.when({ edge: 'Closed' }, () => state),
            Match.orElse(() => ({ ...state, edge: 'Separated' })),
        );
const push = (state: Splitting): Splitting => ({ ...state, fields: [...state.fields, { ...state.current, certain: true }], current: blank, edge: 'Start' });
const delimit = (state: Splitting): Splitting => ({ ...(state.edge === 'Closed' ? state : push(state)), edge: 'Separated' });
const gather = (chunks: readonly Chunk[]): Draft => ({ segments: chunks.filter((chunk): chunk is Segment => chunk._tag === 'Unknown' || (chunk._tag === 'Text' && chunk.text !== '')), certain: true });
// --- [COMPOSITION] ---------------------------------------------------------------------

const quotes = (part: WordPart) => (part.type === 'SglQuoted' && !part.dollar && part.value === '') || (part.type === 'DblQuoted' && Array.isReadonlyArrayEmpty(part.parts));
const positional = (part: WordPart): boolean => (part.type === 'ParamExp' ? part.param?.value === '@' : part.type === 'DblQuoted' && Option.exists(Array.last(part.parts), positional));
const only = (expansion: Expansion): Option.Option<Field> => (expansion._tag === 'Expanded' ? Option.map(Option.liftPredicate(expansion.fields, Predicate.isTupleOf(1)), Array.headNonEmpty) : Option.none());
const text = (expansion: Expansion): Option.Option<string> => (expansion._tag === 'Expanded' && expansion.exact ? Option.flatMap(only(expansion), (field) => field.text) : Option.none());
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
    options?: {
        readonly scope?: Scope;
        readonly braces?: (node: Word | DblQuoted) => Option.Option<Word>;
        readonly role?: Role;
        readonly secret?: (part: WordPart) => boolean;
    },
): { readonly expansion: Expansion; readonly scope: Scope } => {
    const scope = options?.scope ?? Scope.empty(dialect);
    const braces = options?.braces ?? Option.none;
    const role = options?.role ?? 'Argument';
    const secret = options?.secret ?? Function.constFalse;
    const site = place(role, dialect);
    const frame: Frame = { dialect, site, quoted: Option.isSome(site.heredoc), result: false, secret };
    const kept = dialect.zsh && Option.exists(braces(word), ({ parts }) => parts.some((part) => part.type === 'BraceExp'));
    const opaque = { fields: [Field.unknown(Origin.Braces())], exact: false };
    return Option.match(site.braces ? alternate(Option.getOrElse(braces(word), () => word).parts, { dialect, split: braces }, choose) : Option.some([word.parts]), {
        onNone: () => ({ expansion: Expansion.Expanded({ ...opaque, refusals: [] }), scope }),
        onSome: (alternatives) => {
            const [next, words] = Array.mapAccum(alternatives, scope, (from, parts) => {
                const [to, chunks] = expandParts(parts, from, frame);
                const trailing =
                    Option.exists(Array.last(parts), quotes) &&
                    !Option.exists(
                        Array.findLast(parts, (part) => !quotes(part)),
                        positional,
                    );
                const made = Boolean.match(site.single, {
                    onTrue: () => ({ fields: [gather(chunks)], exact: true }),
                    onFalse: (): { readonly fields: readonly Draft[]; readonly exact: boolean } => {
                        const ifs = separators(to);
                        const breaks = Option.map(ifs, (by) => {
                            const [white, hard] = Array.partition(
                                [...by],
                                Filter.fromPredicate((character) => spaces.includes(character)),
                            ).map((characters) => characters.map(RegExp.escape).join(''));
                            return new RegExp(`(?<space>[${white ?? ''}]+)|(?<delimiter>[${hard ?? ''}])|[^${white ?? ''}${hard ?? ''}]+`, 'gu');
                        });
                        const glue = Option.match(ifs, { onNone: () => Option.some(' '), onSome: (by) => Option.fromUndefinedOr([...by][0]) });
                        const read = (chunk: Chunk, at: { readonly literal: boolean; readonly hard: boolean }): readonly ((state: Splitting) => Splitting)[] =>
                            Chunk.$match(chunk, {
                                Break: (broken) =>
                                    Match.value({ hard: at.hard, glue: Option.getOrUndefined(broken.split && dialect.supports('ifsJoin') ? glue : Option.none()) }).pipe(
                                        Match.when({ hard: true }, () => [delimit]),
                                        Match.when({ glue: Match.string }, (found) => read(Chunk.Text({ text: found.glue, quoted: false, split: true, glob: false, secret: false }), at)),
                                        Match.orElse(() => [end(true, dialect.supports('leadingNulls'))]),
                                    ),
                                Items: ({ items, spread }) => {
                                    const compact = items.flatMap((item, index) => {
                                        const lead = index === 0 ? [] : [push];
                                        const body = item === '' ? [] : [append(quote(item))];
                                        return [...lead, ...body];
                                    });
                                    const spaced = Array.intersperse(
                                        items.map((item) => append(quote(item))),
                                        end(false),
                                    );
                                    return spread && !dialect.supports('listNulls') ? compact : spaced;
                                },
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
                                                            Match.when({ space: Match.string }, (found) => (at.hard ? Array.replicate(delimit, found.space.length) : [end(true, dialect.supports('leadingNulls'))])),
                                                            Match.when({ delimiter: Match.string }, () => [delimit]),
                                                            Match.orElse(() => [append({ ...literal, text: piece })]),
                                                        ),
                                                    )
                                                    .toArray(),
                                            onNone: () =>
                                                Match.value({ split: literal.split, empty: literal.text === '' }).pipe(
                                                    Match.when({ split: false, empty: true }, () =>
                                                        literal.quoted
                                                            ? [
                                                                  (state: Splitting): Splitting => {
                                                                      const retained = Match.value({ edge: state.edge, literal: at.literal }).pipe(
                                                                          Match.when({ edge: Match.is('Field', 'Start') }, () => dialect.supports('leadingNulls')),
                                                                          Match.when({ literal: true }, () => dialect.supports('nulls')),
                                                                          Match.orElse(() => dialect.supports('expandedNulls')),
                                                                      );
                                                                      return retained ? { ...state, current: { ...state.current, certain: true }, edge: 'Field' } : state;
                                                                  },
                                                              ]
                                                            : [],
                                                    ),
                                                    Match.when({ split: false }, () => [append(literal)]),
                                                    Match.when({ empty: true }, () => []),
                                                    Match.orElse(() => [append(Chunk.Unknown({ origin: Origin.Variable({ name: 'IFS', origins: HashSet.empty() }), certain: false, many: true }))]),
                                                ),
                                        }),
                                    ),
                            });
                        const [region, steps] = Array.mapAccum(chunks, { open: false, listed: false, hard: false, joined: false }, (held, chunk, at) => {
                            const lone = Chunk.$is('Items')(chunk) && chunk.items.length === 1 && chunk.items[0] === '';
                            const empty = chunk._tag === 'Refusal' || (chunk._tag === 'Text' && chunk.text === '');
                            const regional = chunk._tag === 'Break' || (chunk._tag === 'Text' && chunk.split);
                            const starts = regional && chunk._tag === 'Text' && !held.joined;
                            const hard = regional && (starts ? held.listed && !dialect.supports('listSpaces') : held.hard);
                            const leaked = held.open && lone && !dialect.supports('adjacentNulls');
                            const after = {
                                open: lone || (held.open && empty),
                                listed: chunk._tag === 'Items' && chunk.spread ? Array.isReadonlyArrayNonEmpty(chunk.items) : held.listed && !starts,
                                hard,
                                joined: chunk._tag === 'Break',
                            };
                            return [after, leaked ? [append(Chunk.Unknown({ origin: Origin.Bytes(), certain: true, many: false }))] : read(chunk, { literal: trailing && at === chunks.length - 1, hard })] as const;
                        });
                        const last = steps.flat().reduce((state, step) => step(state), emptySplit);
                        const open = last.edge === 'Field';
                        const pending = !open && region.listed && !dialect.supports('listNulls');
                        const fields = [...last.fields, ...(open ? [last.current] : []), ...(pending ? [{ ...last.current, certain: true }] : [])];
                        const nulled = Array.isReadonlyArrayEmpty(fields) && chunks.every((chunk) => chunk._tag === 'Refusal' || (chunk._tag === 'Text' && chunk.text === '')) && chunks.some((chunk) => chunk._tag === 'Text' && chunk.quoted);
                        return { fields: nulled ? [{ ...blank, certain: true }] : fields, exact: last.exact && (!open || last.current.certain) };
                    },
                });
                const equated = made.fields.map((draft): readonly [Draft, readonly Chunk[]] => {
                    const written = Array.dropWhile(draft.segments, Predicate.not(Chunk.$is('Text')));
                    return Array.head(written).pipe(
                        Option.filter((segment) => dialect.options.equals && !site.single && segment._tag === 'Text' && segment.glob && !segment.quoted && segment.text.startsWith('=') && (segment.text.length > 1 || written.length > 1)),
                        Option.match({
                            onNone: (): readonly [Draft, readonly Chunk[]] => [draft, []],
                            onSome: () => {
                                const hidden = written.some((segment) => segment._tag === 'Text' && segment.secret);
                                const origin = Origin.Command({
                                    name: spell(written).pipe(
                                        Option.filter(() => !hidden),
                                        Option.map((whole) => whole.slice(1)),
                                    ),
                                });
                                return [{ segments: [Chunk.Unknown({ origin, certain: true, many: false })], certain: draft.certain }, [Chunk.Refusal({ origin, certain: false })]];
                            },
                        }),
                    );
                });
                return [to, { exact: made.exact, fields: kept && Array.isReadonlyArrayEmpty(equated) ? [{ ...blank, certain: true }] : equated.map(([draft]) => draft), chunks: [...chunks, ...equated.flatMap(([, refusals]) => refusals)] }] as const;
            });
            const fields = words.flatMap((made) => made.fields.map((draft) => Field.fromSegments(draft.segments, dialect, site.glob)));
            const exact = words.every((made) => made.exact) && !fields.some(Struct.get('isPathGlob'));
            const unmatched = Array.filterMap(fields, Filter.fromPredicateOption(Struct.get('refusedGlob'))).map((origin) => ({ origin, certain: false }));
            const refusals = [...words.flatMap(({ chunks }) => chunks.filter(Chunk.$is('Refusal'))), ...unmatched];
            const certain = pipe(Array.findFirst(refusals, Struct.get('certain')), Option.map(Struct.get('origin')));
            const refused = Option.orElse(certain, () => Option.liftPredicate(Origin.Ambiguous(), () => site.sole && exact && fields.length !== 1));
            const expanded = Expansion.Expanded({
                ...(kept && words.some(({ chunks }) => chunks.some((chunk) => Chunk.$is('Break')(chunk) || (Chunk.$is('Items')(chunk) && chunk.items.length > 1))) ? opaque : { fields, exact }),
                refusals: [...refusals.map(({ origin }) => origin), ...(site.sole && !exact ? [Origin.Ambiguous()] : [])],
            });
            return { expansion: Option.match(refused, { onNone: () => expanded, onSome: (origin) => Expansion.Refused({ origin }) }), scope: next };
        },
    });
};
const { Expanded, Refused, $is, $match } = Data.taggedEnum<Expansion>();
const Expansion = { Expanded, Refused, $is, $match, expand, text, binding, matches };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Expansion };
