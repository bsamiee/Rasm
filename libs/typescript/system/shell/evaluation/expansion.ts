import { Array, Bytes, Chunk, Data, HashSet, Match, Option, Record, Result, String, Struct } from 'effect';
import { type ArithmExpr, type DblQuoted, LangVariant, type Node, type ParamExp, ParExpOperator, ParNamesOperator, type Word, type WordPart } from 'sh-syntax';
import { calculate } from '#/evaluation/calculate';
import { expandBraces } from '#/evaluation/expand-braces';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { splitFields } from '#/evaluation/split-fields';
import { Token } from '#/evaluation/token';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const escapes: Record.ReadonlyRecord<string, string> = { a: '\u0007', b: '\b', e: '\u001B', E: '\u001B', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\', "'": "'", '"': '"', '?': '?' };
const ansi = /\\(?:c(?<caret>[\s\S])|C-(?<chord>[\s\S])|M-(?<meta>[\s\S])|x(?<hex>[\dA-Fa-f]{1,2})|(?<point>[Uu][\dA-Fa-f]+)|(?<octal>[0-7]{1,3})|(?<other>[\s\S]))|(?<plain>[^\\]+|\\$)/gv;

// --- [TYPES] ---------------------------------------------------------------------------

type State = { readonly scope: Scope; readonly errors: Chunk.Chunk<Expansion['errors'][number]> };
type Step = readonly [State, readonly Token[]];
type Draft = Parameters<typeof Field.of>[0];
type Role = { readonly braces: boolean; readonly split: boolean; readonly single: boolean; readonly sole: boolean; readonly tilde: boolean; readonly colons: boolean; readonly named: boolean; readonly heredoc: Option.Option<boolean>; readonly glob: Parameters<typeof Field.of>[2] };
type Reading = { readonly split: (node: Word | DblQuoted) => Option.Option<Word>; readonly secret: (part: WordPart) => boolean; readonly programs: ReadonlyMap<Node, readonly string[]> };
type Frame = Reading & { readonly dialect: Dialect; readonly role: Role; readonly quoted: boolean; readonly result: boolean };
type Carry = { readonly state: State; readonly value: Parameter; readonly splice: Option.Option<readonly Token[]> };
type Operator = (carry: Carry, at: { readonly exp: ParamExp; readonly name: string; readonly plain: boolean }, frame: Frame) => Carry;

class Expansion extends Data.Class<{ readonly fields: readonly Field[]; readonly exact: boolean; readonly errors: readonly { readonly origin: Origin; readonly certain: boolean }[]; readonly scope: Scope }> {
    static of(word: Word, { role: name, scope, ...reading }: Reading & { readonly role: keyof typeof roles; readonly scope: Scope }): Expansion {
        const { dialect } = scope;
        const { split } = reading;
        const role = roles[name](dialect);
        const frame: Frame = { ...reading, dialect, role, quoted: Option.isSome(role.heredoc), result: false };
        const isKept = dialect.isZsh && Option.exists(split(word), ({ parts }) => parts.some((part) => part.type === 'BraceExp'));
        const opaque = { fields: [Field.unknown(Origin.Braces())], exact: false };
        return Option.match(role.braces ? expandBraces(word, { dialect, split }) : Option.some([word.parts]), {
            onNone: () => new Expansion({ ...opaque, errors: [], scope }),
            onSome: (alternatives) => {
                const start: State = { scope, errors: Chunk.empty() };
                const [{ scope: after, errors: met }, words] = Array.mapAccum(alternatives, start, (from, parts) => {
                    const [to, tokens] = expandParts(parts, from, frame);
                    const made = role.single ? { fields: [tokens.filter(isWritten)], exact: true } : splitFields(tokens, parts, to.scope);
                    const drafts: readonly Draft[] = isKept && made.fields.length === 0 ? [[]] : made.fields;
                    const [named, fields] = Array.mapAccum(drafts, to, (state, field): readonly [State, Draft] => {
                        const written = Array.dropWhile(field, ({ _tag }) => _tag !== 'Text');
                        const [first] = written;
                        const names = dialect.options.equals && !role.single && first?._tag === 'Text' && first.glob && !first.quoted && first.text.startsWith('=') && (first.text.length > 1 || written.length > 1);
                        const origin = Origin.Command({ name: written.some((segment) => segment._tag === 'Text' && segment.secret) ? Option.none() : Option.map(spell(written), (text) => text.slice(1)) });
                        return names ? [fail(state, origin, false), [unknown(origin)]] : [state, field];
                    });
                    return [named, { exact: made.exact, isScattered: isKept && tokens.some((token) => token._tag === 'Break' || (token._tag === 'Items' && token.items.length > 1)), fields: fields.map((segments) => Field.of(segments, dialect, role.glob)) }] as const;
                });
                const made = { fields: words.flatMap(Struct.get('fields')), exact: words.every(Struct.get('exact')) };
                const { fields, exact: isSettled } = words.some(Struct.get('isScattered')) ? opaque : made;
                const exact = isSettled && !fields.some(Struct.get('isPathGlob'));
                const unmatched = fields.flatMap(({ globError }) => Option.toArray(globError)).map((origin) => ({ origin, certain: false }));
                const errors = [...met, ...unmatched, ...(role.sole && (!exact || fields.length !== 1) ? [{ origin: Origin.Ambiguous(), certain: exact }] : [])];
                return new Expansion({ ...(errors.some(Struct.get('certain')) ? { fields: [], exact: true } : { fields, exact }), errors, scope: after });
            },
        });
    }

    static calculate(expression: ArithmExpr | null, { scope, ...reading }: Reading & { readonly scope: Scope }): readonly [Scope, ReturnType<typeof measure>[1]] {
        const [state, value] = measure(expression, { scope, errors: Chunk.empty() }, { ...reading, dialect: scope.dialect, role: operand, quoted: false, result: false });
        return [state.scope, value];
    }

    get failed(): Option.Option<Origin> {
        return Option.map(Array.findFirst(this.errors, Struct.get('certain')), Struct.get('origin'));
    }

    get text(): Option.Option<string> {
        return this.fields.length === 1 ? Option.flatMap(Array.head(this.fields), Struct.get('text')) : Option.none();
    }

    get parameter(): Parameter {
        return Parameter.from(this.text, [...this.fields.flatMap(({ origins }) => Array.fromIterable(origins)), ...this.errors.map(Struct.get('origin'))]);
    }

    matches(candidate: string): Option.Option<boolean> {
        return this.fields.length === 1 ? Option.flatMap(Array.head(this.fields), (field) => field.matches(candidate)) : Option.none();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SITES]

const operand: Role = { braces: false, split: false, single: true, sole: false, tilde: true, colons: false, named: false, heredoc: Option.none(), glob: Option.none() };
const roles = {
    Operand: () => operand,
    Argument: ({ options, variant }: Dialect): Role => ({ ...operand, braces: options.braceexpand, split: true, single: false, named: variant === LangVariant.LangBash && !options.posix, glob: Option.some('Paths') }),
    Redirect: ({ options }: Dialect): Role => ({ ...operand, braces: options.braceexpand, split: !options.posix, single: false, sole: !options.multios, glob: options.posix ? Option.none() : Option.some('Paths') }),
    Assignment: (): Role => ({ ...operand, colons: true }),
    Pattern: (): Role => ({ ...operand, glob: Option.some('Strings') }),
    Heredoc: (): Role => ({ ...operand, tilde: false, heredoc: Option.some(true) }),
    VerbatimHeredoc: (): Role => ({ ...operand, tilde: false, heredoc: Option.some(false) }),
};

// --- [TOKENS]

const isWritten = (token: Token): token is Extract<Token, { readonly _tag: 'Text' | 'Unknown' }> => token._tag === 'Unknown' || (token._tag === 'Text' && token.text !== '');
const fail = (state: State, origin: Origin, certain: boolean): State => ({ ...state, errors: Chunk.append(state.errors, { origin, certain }) });
const quote = (text: string, secret = false) => Token.Text({ text, quoted: true, split: false, glob: false, secret });
const unknown = (origin: Origin) => Token.Unknown({ origins: HashSet.make(origin), certain: true, many: false });
const splits = ({ role, dialect }: Pick<Frame, 'role' | 'dialect'>, exp?: ParamExp) => role.split && (exp?.split === 1 || (dialect.options.wordsplit && exp?.split !== 2));
const emit = (text: string, frame: Frame, exp?: ParamExp) => Token.Text({ text, quoted: frame.quoted, split: !frame.quoted && splits(frame, exp), glob: !frame.quoted && Option.isSome(frame.role.glob) && (exp?.globSubst === 1 || (frame.dialect.options.globsubst && exp?.globSubst !== 2)), secret: false });
const toUnknown = (origins: HashSet.HashSet<Origin>, frame: Frame, exp?: ParamExp) => Token.Unknown({ origins, certain: frame.quoted || frame.role.single, many: !frame.role.single && !frame.quoted && splits(frame, exp) });
const spell = (tokens: readonly Token[], write = ({ text }: Extract<Token, { readonly _tag: 'Text' }>) => text): Option.Option<string> =>
    Option.map(Option.all(tokens.map(Token.$match({ Text: (held) => Option.some(write(held)), Break: () => Option.some(' '), Items: ({ items }) => Option.some(items.join(' ')), Unknown: () => Option.none() }))), Array.join(''));

// --- [PARAMETERS]

const nameOf = (exp: ParamExp) => exp.param?.value ?? '';
const named = (name: string) => Origin.Variable({ name, origins: HashSet.empty() });
const measure = (expression: ArithmExpr | null, from: State, frame: Frame) =>
    calculate(expression, from, {
        dialect: frame.dialect,
        text: (word, at) => {
            const [next, tokens] = expandWord(word, at, frame);
            return [next, spell(tokens)];
        },
    });
const compute = (expression: ArithmExpr | null, from: State, frame: Frame): readonly [State, Option.Option<bigint>] => {
    const [state, integer] = measure(expression, from, frame);
    const known = integer.pipe(Result.getSuccess, Option.flatten);
    return [Option.isNone(known) ? fail(state, Origin.Arithmetic(), Result.isFailure(integer)) : state, known];
};
const refer: (exp: ParamExp, from: State, frame: Frame) => readonly [State, Parameter] = Match.fn((...[exp]: Parameters<typeof refer>) => exp).pipe(
    Match.withReturnType<readonly [State, Parameter]>(),
    Match.when({ nestedParam: { type: 'ParamExp' } }, ({ nestedParam }, _, from, frame) => {
        const inner = resolve(nestedParam, from, frame);
        return [inner.state, Option.match(inner.splice, { onNone: () => inner.value, onSome: (tokens) => inner.value.set(spell(tokens)) })];
    }),
    Match.when({ nestedParam: Match.defined }, ({ nestedParam }, _, from, { programs }) => [from, Parameter.unknown([Origin.Substitution({ programs: programs.get(nestedParam) ?? [] })])]),
    Match.whenOr({ excl: true, index: Match.defined }, { excl: true, names: (names: ParNamesOperator) => names !== ParNamesOperator.None }, (exp, _, from) => [from, from.scope.get(nameOf(exp)).toUnknown({ list: true })]),
    Match.when({ excl: true }, (exp, _, from) => {
        const direct = from.scope.get(nameOf(exp));
        const target = Option.filter(direct.text, (held) => /^(?:[A-Z_a-z]\w*|\d+|[#*@])$/v.test(held));
        return [from, Option.match(target, { onNone: () => direct.toUnknown({ list: false }), onSome: (held) => from.scope.get(held) })];
    }),
    Match.orElse((exp, _, from) => [from, from.scope.get(nameOf(exp))]),
);
const look = (exp: ParamExp, from: State, frame: Frame): readonly [State, Parameter] => {
    const [state, base] = refer(exp, from, frame);
    const [mark, ...others] = exp.index?.type === 'Word' ? exp.index.parts : [];
    const spread = mark?.type === 'Lit' && others.length === 0 ? Option.fromUndefinedOr(spreads.get(mark.value)) : Option.none();
    const whole = Scope.identifier.test(nameOf(exp)) && !frame.dialect.isZsh ? base.first() : base;
    const indexed = (): readonly [State, Parameter] => {
        const [next, position] = compute(exp.index, state, frame);
        return [next, base.index(position, frame.dialect)];
    };
    return exp.index === null ? [state, whole] : Option.match(spread, { onNone: indexed, onSome: (held) => [state, frame.dialect.isZsh && !base.list ? base : base.all(held)] });
};
const spreads: ReadonlyMap<string, boolean> = new Map([
    ['@', true],
    ['*', false],
]);
const expandPattern = (pattern: readonly WordPart[] | undefined, carry: Carry, frame: Frame): readonly [Carry, Option.Option<Field>] => {
    const role = roles.Pattern();
    const [state, tokens] = expandParts(pattern ?? [], carry.state, { ...frame, role, quoted: false, result: false });
    return [{ ...carry, state }, pattern === undefined ? Option.none() : Option.some(Field.of(tokens.filter(isWritten), frame.dialect, role.glob))];
};
const keep: Operator = (carry) => carry;
const forget: Operator = (carry) => ({ ...carry, value: carry.value.toUnknown() });
const demand =
    (certain: boolean): Operator =>
    ({ value, state, splice }, { name }) => ({ value: value.toUnknown(), state: fail(state, named(name), certain), splice });
const substitute =
    (given: boolean): Operator =>
    ({ value, state }, { exp, plain }, frame) => {
        const [next, tokens] = given ? expandParts(exp.exp?.word?.parts ?? [], state, { ...frame, result: true }) : [state, []];
        const empty = given ? Token.Text({ text: '', quoted: frame.quoted, split: false, glob: false, secret: false }) : emit('', frame, exp);
        const spelled = !frame.quoted && splits(frame, exp) ? value.toUnknown({ list: true }) : value.set(spell(tokens));
        return plain ? { value, state: next, splice: Option.some(tokens.length === 0 ? [empty] : tokens) } : { value: spelled, state: next, splice: Option.none() };
    };
const assign: Operator = ({ value, state, splice }, { exp, name }, frame) => {
    const [next, tokens] = expandWord(exp.exp?.word, state, frame);
    const spelled = spell(tokens);
    const isNamed = Scope.identifier.test(name);
    const isWhole = isNamed && exp.index === null;
    const written = isWhole ? Parameter.from(spelled, value.origins) : next.scope.get(name).toUnknown({ list: true });
    const isFailed = !isNamed && !frame.dialect.isZsh;
    const assigned = { ...next, scope: isNamed ? next.scope.set(name, written) : next.scope.position(Option.none()) };
    return { value: value.set(isWhole ? spelled : Option.none()), state: isFailed ? fail(next, named(name), true) : assigned, splice };
};
const test =
    (colon: boolean, { empty, full, doubtful = forget }: { readonly empty: Operator; readonly full: Operator; readonly doubtful?: Operator }): Operator =>
    (carry, at, frame) =>
        Option.match(carry.value.isEmpty(colon, frame.dialect), { onNone: () => doubtful, onSome: (isEmpty) => (isEmpty ? empty : full) })(carry, at, frame);
const remove =
    (cut: Parameters<Parameter['remove']>[1]): Operator =>
    (carry, { exp }, frame) => {
        const [next, pattern] = expandPattern(exp.exp?.word?.parts, carry, frame);
        return Option.match(pattern, { onNone: () => next, onSome: (field) => ({ ...next, value: next.value.remove(field, cut) }) });
    };
const support =
    (feature: Parameters<Dialect['supports']>[0], change: (value: Parameter, exp: ParamExp) => Parameter): Operator =>
    ({ value, state, splice }, { exp }, { dialect }) =>
        dialect.supports(feature) ? { value: change(value, exp), state, splice } : { value: value.toUnknown(), state: fail(state, Origin.Unsupported(), true), splice };
const recase = (change: (text: string) => string) => support('caseModification', (value, exp) => (exp.exp?.word === null ? value.recase(change) : value.toUnknown()));
const operators: Record<ParExpOperator, Operator> = {
    [ParExpOperator.DefaultUnset]: test(false, { empty: substitute(true), full: keep }),
    [ParExpOperator.DefaultUnsetOrNull]: test(true, { empty: substitute(true), full: keep }),
    [ParExpOperator.AlternateUnset]: test(false, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AlternateUnsetOrNull]: test(true, { empty: substitute(false), full: substitute(true) }),
    [ParExpOperator.AssignUnset]: test(false, { empty: assign, full: keep }),
    [ParExpOperator.AssignUnsetOrNull]: test(true, { empty: assign, full: keep }),
    [ParExpOperator.ErrorUnset]: test(false, { empty: demand(true), full: keep, doubtful: demand(false) }),
    [ParExpOperator.ErrorUnsetOrNull]: test(true, { empty: demand(true), full: keep, doubtful: demand(false) }),
    [ParExpOperator.RemSmallPrefix]: remove((step) => [0, step]),
    [ParExpOperator.RemLargePrefix]: remove((step, length) => [0, length - step]),
    [ParExpOperator.RemSmallSuffix]: remove((step, length) => [length - step, length]),
    [ParExpOperator.RemLargeSuffix]: remove((step, length) => [step, length]),
    [ParExpOperator.UpperFirst]: recase(String.capitalize),
    [ParExpOperator.UpperAll]: recase(String.toUpperCase),
    [ParExpOperator.LowerFirst]: recase(String.uncapitalize),
    [ParExpOperator.LowerAll]: recase(String.toLowerCase),
    [ParExpOperator.OtherParamOps]: support('parameterTransformation', (value) => value.toUnknown()),
    [ParExpOperator.MatchEmpty]: forget,
    [ParExpOperator.ArrayExclude]: forget,
    [ParExpOperator.ArrayIntersect]: forget,
};
const slice: Operator = (carry, { exp, name }, frame) => {
    const [state, edges] = Array.mapAccum([exp.slice?.offset ?? null, ...Array.fromNullishOr(exp.slice?.length)], carry.state, (at, edge) => compute(edge, at, frame));
    const [, end = Option.none()] = edges;
    const isFailed = Option.exists(end, (count) => count < 0n) && (carry.value.list || !frame.dialect.supports('negativeLength'));
    const doubted = carry.value.toUnknown({ origins: HashSet.make(Origin.Arithmetic()) });
    const value = Option.match(isFailed ? Option.none() : Option.all(edges), { onNone: () => doubted, onSome: (bounds) => carry.value.slice(bounds, Scope.identifier.test(name) ? [] : [state.scope.name], frame.dialect) });
    return Option.isSome(carry.value.items) && Option.isNone(value.items) ? { ...carry, value: doubted, state: fail(state, Origin.Arithmetic(), isFailed) } : { ...carry, value, state };
};
const replace: Operator = (carry, { exp: { repl } }, frame) => {
    const { dialect } = frame;
    const every = repl?.all === true;
    const [lead, ...rest] = repl?.orig?.parts ?? [];
    const anchor = lead?.type === 'Lit' && (dialect.isZsh || !every) ? Option.liftPredicate(lead.value.charAt(0), (mark) => mark === '#' || mark === '%') : Option.none();
    const [searched, pattern] = expandPattern(lead?.type === 'Lit' && Option.isSome(anchor) ? [{ ...lead, value: lead.value.slice(1) }, ...rest] : repl?.orig?.parts, carry, frame);
    const [state, replacement] = expandWord(repl?.with, searched.state, frame);
    const put = (match: string) => spell(replacement, ({ text, quoted }) => (dialect.options.patsub && !quoted ? text.replaceAll('&', match) : text));
    const global = every ? Option.some('/' as const) : Option.none();
    return { ...searched, state, value: Option.match(pattern, { onNone: () => searched.value.toUnknown(), onSome: (field) => searched.value.replace(field, Option.firstSomeOf([anchor, global]), put) }) };
};
const resolve = (exp: ParamExp, from: State, frame: Frame, trail: readonly string[] = []): Carry => {
    const letters = [...exp.modifiers.map(({ value }) => value), ...trail];
    const flags = exp.flags?.value ?? '';
    const [state, found] = look(exp, from, frame);
    const at = { exp, name: nameOf(exp), plain: letters.length === 0 && flags === '' && !exp.length && exp.slice === null && exp.repl === null };
    const steps = [...(exp.exp === null ? [] : [operators[exp.exp.op]]), ...(exp.slice === null ? [] : [slice]), ...(exp.repl === null ? [] : [replace])];
    const carry = steps.reduce<Carry>((held, step) => step(held, at, frame), { state, value: exp.isSet ? found.exists(frame.dialect) : found, splice: Option.none() });
    const modified = letters.reduce((held, letter) => held.modify(letter, carry.state.scope.get('PWD').text), carry.value);
    const isPartial = exp.width || exp.rcExpand === 1 || exp.subscripts.length > 0 || (exp.names !== ParNamesOperator.None && !exp.excl);
    const measured = exp.length ? modified.measure() : modified;
    const whole = flags === '' ? Option.some(measured) : measured.flag(flags, frame.quoted);
    const flagged = isPartial ? Option.none() : whole;
    return Option.match(flagged, { onNone: () => ({ ...carry, value: carry.value.toUnknown({ list: true }), splice: Option.none() }), onSome: (value) => ({ ...carry, value }) });
};
const render = ({ state, value }: Carry, exp: ParamExp, frame: Frame): Step => {
    const { role, quoted, dialect } = frame;
    const { items: held, list, spread, origins } = value;
    const isUnset = Option.exists(held, (items) => !list && items.length === 0);
    const separator = spread && role.single && dialect.variant === LangVariant.LangBash ? Option.some(' ') : Option.map(state.scope.separators, (by) => by.charAt(0));
    const join = (items: readonly string[], write: (text: string) => Token) => [Option.match(separator, { onNone: () => unknown(named('IFS')), onSome: (by) => write(items.join(by)) })];
    const show = (text: string): Token => emit(text, frame, exp);
    const several = (items: readonly string[]) =>
        Match.value({ quoted, single: role.single, spread, empty: items.length === 0 }).pipe(
            Match.withReturnType<readonly Token[]>(),
            Match.whenOr({ single: true }, { quoted: true, spread: false, empty: true }, () => join(items, show)),
            Match.when({ quoted: true, spread: true }, () => [Token.Items({ items, spread })]),
            Match.when({ quoted: true }, () => join(items, (text) => Token.Items({ items: [text], spread }))),
            Match.orElse(() => Array.intersperse(items.map(show), Token.Break({ split: splits(frame, exp) }))),
        );
    const one = ([text]: readonly string[]) => (text === undefined && !quoted && !role.single ? [] : [show(text ?? '')]);
    const tokens = Option.match(held, { onNone: () => [list ? Token.Unknown({ origins, certain: false, many: !role.single }) : toUnknown(origins, frame, exp)], onSome: list ? several : one });
    return [dialect.options.nounset && (isUnset || Option.isNone(held)) ? fail(state, named(nameOf(exp)), isUnset) : state, tokens];
};

// --- [QUOTES]

const control = (character: string) => (character === '?' ? 0x7f : (character.codePointAt(0) ?? 0) & 0x1f);
const forms: Record.ReadonlyRecord<string, (held: string, dialect: Dialect) => Option.Option<string | readonly number[]>> = {
    plain: Option.some,
    caret: (held, { isZsh }) => Option.some(isZsh ? `c${held}` : [control(held)]),
    chord: (held, { isZsh }) => Option.some(isZsh ? [control(held)] : `\\C-${held}`),
    meta: (held, { isZsh }) => Option.some(isZsh ? [0x80 + ((held.codePointAt(0) ?? 0) & 0x7f)] : `\\M-${held}`),
    hex: (held) => Option.some([Number.parseInt(held, 16)]),
    octal: (held) => Option.some([Number.parseInt(held, 8) & 0xff]),
    point: (held, dialect) => {
        const digits = held.slice(1, held.startsWith('u') ? 5 : 9);
        const code = Number.parseInt(digits, 16);
        const rest = held.slice(1 + digits.length);
        const [letter, width] = code < 0x1_00_00 ? (['u', 4] as const) : (['U', 8] as const);
        const character = Option.filter(Option.liftThrowable(globalThis.String.fromCodePoint)(code), String.isWellFormed);
        return Match.value({ known: dialect.supports('unicode'), converts: code <= 0x7f || dialect.supports('wide'), narrow: dialect.supports('narrow') }).pipe(
            Match.withReturnType<Option.Option<string | readonly number[]>>(),
            Match.when({ known: false }, () => Option.some(`\\${held}`)),
            Match.when({ converts: true }, () => character.pipe(Option.match({ onNone: () => [0xff], onSome: (text) => `${text}${rest}` }), Option.some)),
            Match.when({ narrow: true }, () => (dialect.isZsh ? Option.none() : Option.some(`\\${letter}${code.toString(16).toUpperCase().padStart(width, '0')}${rest}`))),
            Match.orElse(() => Option.some([0xff])),
        );
    },
    other: (held, { isZsh }) => Option.some(escapes[held] ?? (isZsh ? held : `\\${held}`)),
};
const decode = (value: string, state: State, dialect: Dialect, secret: boolean): Step => {
    const units = Array.fromIterable(value.matchAll(ansi)).flatMap(({ groups }: { readonly groups?: Readonly<Record<string, string | undefined>> | undefined }) =>
        Record.toEntries(groups ?? {}).flatMap(([form, held]) => (held === undefined ? [] : [Option.flatMap(Record.get(forms, form), (write) => write(held, dialect))])),
    );
    const written = Option.map(Option.all(units), (held) => Bytes.concat(held.map((unit) => (String.isString(unit) ? encoder.encode(unit) : Uint8Array.from(unit)))));
    return Option.match(written, {
        onNone: () => [fail(state, Origin.Bytes(), true), []],
        onSome: (bytes) => {
            const nul = dialect.isZsh ? -1 : bytes.indexOf(0);
            const text = Option.liftThrowable((held: Uint8Array) => decoder.decode(held))(nul === -1 ? bytes : bytes.subarray(0, nul));
            return [state, [Option.match(text, { onNone: () => unknown(Origin.Bytes()), onSome: (held) => quote(held, secret) })]];
        },
    });
};

// --- [WORDS]

const expandTilde = (prefix: string, state: State, { isZsh }: Dialect, next: WordPart | undefined): Option.Option<Step> => {
    const user = prefix.slice(1);
    const first = next?.type === 'DblQuoted' ? next.parts[0] : next;
    const opened = first?.type === 'Lit' || (first?.type === 'SglQuoted' && !first.dollar) ? first.value : undefined;
    const home = (of: Option.Option<string>): Step => [isZsh && Option.isSome(of) ? fail(state, Origin.Home({ user: of }), false) : state, [unknown(Origin.Home({ user: of }))]];
    const stacked = (name: string): Step => {
        const { items, text, origins } = state.scope.get(name);
        const missing = Option.isSome(items) ? quote(prefix) : Token.Unknown({ origins, certain: true, many: false });
        return [state, [Option.match(text, { onNone: () => missing, onSome: (path) => quote(path) })]];
    };
    return Match.value({ open: next !== undefined, isZsh, slashed: opened?.startsWith('/') === true, user }).pipe(
        Match.withReturnType<Option.Option<Step>>(),
        Match.when({ open: true, isZsh: false }, () => Option.none()),
        Match.when({ open: true, slashed: false }, () => Option.some(user).pipe(home, Option.some)),
        Match.when({ user: '' }, () => state.scope.get('HOME').text.pipe(Option.match({ onNone: () => home(Option.none()), onSome: (path): Step => [state, [quote(path)]] }), Option.some)),
        Match.when({ user: '+' }, () => Option.some(stacked('PWD'))),
        Match.when({ user: '-' }, () => Option.some(stacked('OLDPWD'))),
        Match.when({ user: (name: string) => /^[+\-](?!\d+$)/v.test(name) }, () => Option.some([state, [quote(prefix)]])),
        Match.orElse(() => Option.some(user).pipe(home, Option.some)),
    );
};
const write = (text: string, frame: Frame, secret: boolean): readonly Token[] => {
    const { role, quoted, result } = frame;
    const escapable = Option.contains(role.heredoc, true) ? /\\(?:\n|(?<escaped>[$\\`]))/gv : /\\(?:\n|(?<escaped>["$\\`]))/gv;
    const verbatim = Option.contains(role.heredoc, false) ? text : text.replaceAll(escapable, '$<escaped>');
    const bare = () =>
        text
            .matchAll(/\\(?<escaped>[\s\S])|(?<plain>[^\\]+)|\\$/gv)
            .flatMap(({ groups: { escaped = '\\', plain } = {} }: RegExpExecArray) => {
                const held = escaped === '\n' ? [] : [quote(escaped, secret)];
                return plain === undefined ? held : [Token.Text({ text: plain, quoted: false, split: result && splits(frame), glob: Option.isSome(role.glob), secret })];
            })
            .toArray();
    const written = quoted || Option.isSome(role.heredoc) ? [quote(verbatim, secret)] : bare();
    return text === '' ? [] : written;
};
const expandParts = (parts: readonly WordPart[], from: State, frame: Frame): Step => {
    const { role, quoted, dialect } = frame;
    const [head] = parts;
    const colons = !quoted && (role.colons || (role.named && head?.type === 'Lit' && Scope.assignment.test(head.value)));
    const items = colons ? parts.flatMap((part): readonly WordPart[] => (part.type === 'Lit' ? part.value.split(/(?<=:|^[A-Z_a-z]\w*=)(?=~)/v).map((value) => ({ ...part, value })) : [part])) : parts;
    const trailOf = (at: number): readonly string[] => {
        const part = items[at];
        const next = items[at + 1];
        return dialect.isZsh && part?.type === 'ParamExp' && part.short && next?.type === 'Lit' ? Array.fromIterable(next.value.matchAll(/:(?<letter>[&APQacehlq-u])/gvy)).map(([, letter = '']) => letter) : [];
    };
    const [to, tokens] = Array.mapAccum(items, from, (state, part, at) => {
        const before = items[at - 1];
        const after = items[at + 1];
        const opens = role.tilde && !quoted && (at === 0 || (colons && before?.type === 'Lit' && /(?::|^[A-Z_a-z]\w*=)$/v.test(before.value)));
        return expandPart(part, state, frame, { trail: trailOf(at), skip: trailOf(at - 1).length * 2, tilde: opens ? Option.some(colons ? /^~[^\/:\\]*/v : /^~[^\/\\]*/v) : Option.none(), after });
    });
    return [to, tokens.flat()];
};
const substituted = (node: Node, { programs }: Frame) => HashSet.make(Origin.Substitution({ programs: programs.get(node) ?? [] }));
const expandPart: (part: WordPart, state: State, frame: Frame, at: { readonly trail: readonly string[]; readonly skip: number; readonly tilde: Option.Option<RegExp>; readonly after: WordPart | undefined }) => Step = Match.fn((...[part]: Parameters<typeof expandPart>) => part).pipe(
    Match.withReturnType<Step>(),
    Match.discriminatorsExhaustive('type')({
        Lit: (lit, _, state, frame, { skip, tilde, after }) => {
            const text = lit.value.slice(skip);
            const secret = frame.secret(lit);
            const prefix = tilde.pipe(
                Option.flatMap((form) => Option.fromUndefinedOr(form.exec(text)?.[0])),
                Option.getOrElse(() => ''),
            );
            const opened = prefix === '' ? Option.none() : expandTilde(prefix, state, frame.dialect, text === prefix ? after : undefined);
            return Option.match(opened, { onNone: () => [state, write(text, frame, secret)], onSome: ([next, held]) => [next, [...held, ...write(text.slice(prefix.length), frame, secret)]] });
        },
        SglQuoted: (single, _, state, frame) => {
            const { value, dollar } = single;
            const secret = frame.secret(single);
            return dollar && !frame.quoted ? decode(value, state, frame.dialect, secret) : [state, [quote(frame.quoted ? `${dollar ? '$' : ''}'${value}'` : value, secret)]];
        },
        DblQuoted: ({ parts }, _, state, frame) => (parts.length === 0 ? [state, [quote('')]] : expandParts(parts, state, { ...frame, quoted: true })),
        ParamExp: (exp, _, state, frame, { trail }) => {
            const carry = resolve(exp, state, frame, trail);
            return Option.match(carry.splice, { onNone: () => render(carry, exp, frame), onSome: (held) => [carry.state, held] });
        },
        CmdSubst: (node, _, state, frame) => [state, [toUnknown(substituted(node, frame), frame)]],
        ProcSubst: (node, _, state, frame) => [state, [Token.Unknown({ origins: substituted(node, frame), certain: true, many: false })]],
        ArithmExp: ({ x }, _, state, frame) => {
            const [next, value] = compute(x, state, frame);
            return [next, [Option.match(value, { onNone: () => toUnknown(HashSet.make(Origin.Arithmetic()), frame), onSome: (held) => emit(`${held}`, frame) })]];
        },
        ExtGlob: ({ pattern }, _, state, { role }) => [state, [Token.Unknown({ origins: HashSet.make(Origin.Glob({ text: pattern?.value ?? '' })), certain: false, many: !role.single && Option.isSome(role.glob) })]],
        BraceExp: (_brace, _, state) => [state, [Token.Unknown({ origins: HashSet.make(Origin.Braces()), certain: false, many: true })]],
    }),
);
const expandWord = (word: Word | null | undefined, state: State, frame: Frame): Step => expandParts(word?.parts ?? [], state, { ...frame, quoted: false, result: false });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Expansion };
