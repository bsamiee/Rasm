import { Array, Bytes, Data, HashSet, Match, Option, Record, Result, String, Struct } from 'effect';
import { type DblQuoted, type Node, type ParamExp, ParExpOperator, ParNamesOperator, type Word, type WordPart } from 'sh-syntax';
import { calculate } from '#/evaluation/calculate';
import { expandBraces } from '#/evaluation/expand-braces';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { splitFields } from '#/evaluation/split-fields';
import type { Dialect } from '#/syntax/dialect';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const escapes: Record.ReadonlyRecord<string, string> = { a: '\u0007', b: '\b', e: '\u001B', E: '\u001B', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\', "'": "'", '"': '"', '?': '?' };
const ansi = /\\(?:c(?<caret>[\s\S])|C-(?<chord>[\s\S])|M-(?<meta>[\s\S])|x(?<hex>[\dA-Fa-f]{1,2})|(?<point>[Uu][\dA-Fa-f]+)|(?<octal>[0-7]{1,3})|(?<other>[\s\S]))|(?<plain>[^\\]+|\\$)/gv;
const spreads: Record.ReadonlyRecord<string, boolean> = { '@': true, '*': false };

// --- [TYPES] ---------------------------------------------------------------------------

type Token = Parameters<typeof splitFields>[0][number];
const Token = Data.taggedEnum<Token>();

type Step = readonly [Scope, readonly Token[]];
type Segments = ReturnType<typeof splitFields>['fields'][number];
type Role = { readonly braces: boolean; readonly split: boolean; readonly single: boolean; readonly sole: boolean; readonly tilde: boolean; readonly colons: boolean; readonly assigns: boolean; readonly heredoc: Option.Option<boolean>; readonly glob: Parameters<typeof Field.of>[2] };
type Reading = { readonly split: (node: Word | DblQuoted) => Option.Option<Word>; readonly secret: (part: WordPart) => boolean; readonly programs: ReadonlyMap<Node, readonly string[]> };
type Frame = Reading & { readonly role: Role; readonly quoted: boolean; readonly result: boolean };
type Carry = { readonly scope: Scope; readonly value: Parameter; readonly splice: Option.Option<readonly Token[]> };
type Operator = (carry: Carry, target: { readonly exp: ParamExp; readonly name: string; readonly isPlain: boolean }, frame: Frame) => Carry;

class Expansion extends Data.Class<{ readonly fields: readonly Field[]; readonly exact: boolean; readonly errors: Scope['errors']; readonly scope: Scope }> {
    static of(word: Word, { role: name, scope, ...reading }: Reading & { readonly role: keyof typeof roles; readonly scope: Scope }): Expansion {
        const { dialect } = scope;
        const { split } = reading;
        const role = roles[name](dialect);
        const frame: Frame = { ...reading, role, quoted: Option.isSome(role.heredoc), result: false };
        const isBraced = dialect.isZsh && Option.exists(split(word), ({ parts }) => parts.some((part) => part.type === 'BraceExp'));
        const opaque = { fields: [Field.unknown(Origin.Braces())], exact: false };
        return Option.match(role.braces ? expandBraces(word, { dialect, split }) : Option.some([word.parts]), {
            onNone: () => new Expansion({ ...opaque, errors: [], scope }),
            onSome: (alternatives) => {
                const [after, words] = Array.mapAccum(alternatives, scope.recover(), (from, parts) => {
                    const [to, tokens] = expandParts(parts, from, frame);
                    const splitResult = role.single ? { fields: [tokens.filter(isWritten)], exact: true } : splitFields(tokens, parts, to);
                    const drafts: readonly Segments[] = isBraced && splitResult.fields.length === 0 ? [[]] : splitResult.fields;
                    const [last, fields] = Array.mapAccum(drafts, to, findCommand(role));
                    const isScattered = isBraced && tokens.some((token) => token._tag === 'Break' || (token._tag === 'Items' && token.items.length > 1));
                    return [last, { exact: splitResult.exact, isScattered, fields: fields.map((segments) => Field.of(segments, dialect, role.glob)) }] as const;
                });
                const { fields, exact: isSettled } = words.some(Struct.get('isScattered')) ? opaque : { fields: words.flatMap(Struct.get('fields')), exact: words.every(Struct.get('exact')) };
                const exact = isSettled && !fields.some(Struct.get('isPathGlob'));
                const unmatched = fields.flatMap(({ globError }) => Option.toArray(globError)).map((origin) => ({ origin, certain: false }));
                const errors = [...after.errors, ...unmatched, ...(role.sole && (!exact || fields.length !== 1) ? [{ origin: Origin.Ambiguous(), certain: exact }] : [])];
                return new Expansion({ ...(errors.some(Struct.get('certain')) ? { fields: [], exact: true } : { fields, exact }), errors, scope: after.recover() });
            },
        });
    }

    static calculate(node: Parameters<typeof calculate>[0], { scope, ...reading }: Reading & { readonly scope: Scope }): Expansion {
        const [after, integer] = measure(node, scope.recover(), { ...reading, role: operand, quoted: false, result: false });
        const field = Option.match(integer, { onNone: () => Field.unknown(Origin.Arithmetic()), onSome: (value) => Field.known(`${value}`) });
        return new Expansion({ fields: [field], exact: true, errors: after.errors, scope: after.recover() });
    }

    get failed(): Option.Option<Origin> {
        return Option.map(Array.findFirst(this.errors, Struct.get('certain')), Struct.get('origin'));
    }

    get text(): Option.Option<string> {
        return this.fields.length === 1 ? Option.flatMap(Array.head(this.fields), Struct.get('text')) : Option.none();
    }

    get truth(): Option.Option<boolean> {
        return Option.isSome(this.failed) ? Option.some(false) : Option.map(this.text, (text) => text !== '0');
    }

    get parameter(): Parameter {
        return Parameter.from(this.text, [...this.fields.flatMap(({ origins }) => Array.fromIterable(origins)), ...this.errors.map(Struct.get('origin'))]);
    }

    matches(candidate: string): Option.Option<boolean> {
        return this.fields.length === 1 ? Option.flatMap(Array.head(this.fields), (field) => field.matches(candidate)) : Option.none();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROLES]

const operand: Role = { braces: false, split: false, single: true, sole: false, tilde: true, colons: false, assigns: false, heredoc: Option.none(), glob: Option.none() };
const argument = ({ options, isBash }: Dialect): Role => ({ ...operand, braces: options.braceexpand, split: true, single: false, assigns: isBash && !options.posix, glob: Option.some('Paths') });
const roles = {
    Operand: () => operand,
    Evaluated: () => operand,
    Regex: () => operand,
    Argument: argument,
    Declared: argument,
    Redirect: ({ options }: Dialect): Role => ({ ...operand, braces: options.braceexpand, split: !options.posix, single: false, sole: !options.multios, glob: options.posix ? Option.none() : Option.some('Paths') }),
    Assignment: (): Role => ({ ...operand, colons: true }),
    Pattern: (): Role => ({ ...operand, glob: Option.some('Strings') }),
    Heredoc: (): Role => ({ ...operand, tilde: false, heredoc: Option.some(true) }),
    VerbatimHeredoc: (): Role => ({ ...operand, tilde: false, heredoc: Option.some(false) }),
};

// --- [TOKENS]

const isWritten = (token: Token): token is Segments[number] => token._tag === 'Unknown' || (token._tag === 'Text' && token.text !== '');
const quote = (text: string, secret = false) => Token.Text({ text, quoted: true, split: false, glob: false, secret });
const toUnknown = (origin: Origin) => Token.Unknown({ origins: HashSet.make(origin), certain: true, isMultiple: false });
const splits = ({ options }: Dialect, { role, quoted }: Frame, exp?: ParamExp) => role.split && !quoted && (exp?.split === 1 || (options.wordsplit && exp?.split !== 2));
const emit = (text: string, { dialect }: Scope, frame: Frame, exp?: ParamExp) => Token.Text({ text, quoted: frame.quoted, split: splits(dialect, frame, exp), glob: !frame.quoted && Option.isSome(frame.role.glob) && (exp?.globSubst === 1 || (dialect.options.globsubst && exp?.globSubst !== 2)), secret: false });
const emitUnknown = (origins: HashSet.HashSet<Origin>, { dialect }: Scope, frame: Frame, exp?: ParamExp) => Token.Unknown({ origins, certain: frame.quoted || frame.role.single, isMultiple: !frame.role.single && splits(dialect, frame, exp) });
const spell = (tokens: readonly Token[], write = ({ text }: Extract<Token, { readonly _tag: 'Text' }>) => text): Option.Option<string> =>
    Option.map(Option.all(tokens.map(Token.$match({ Text: (token) => Option.some(write(token)), Break: () => Option.some(' '), Items: ({ items }) => Option.some(items.join(' ')), Unknown: () => Option.none() }))), Array.join(''));
const isSecret = (token: Token) => token._tag === 'Text' && token.secret;
const findCommand =
    (role: Role) =>
    (scope: Scope, segments: Segments): readonly [Scope, Segments] => {
        const commandSegments = Array.dropWhile(segments, ({ _tag }) => _tag !== 'Text');
        const [first] = commandSegments;
        const names = scope.dialect.options.equals && !role.single && first?._tag === 'Text' && first.glob && !first.quoted && first.text.startsWith('=') && (first.text.length > 1 || commandSegments.length > 1);
        const origin = Origin.Command({ name: commandSegments.some(isSecret) ? Option.none() : Option.map(spell(commandSegments), String.slice(1)) });
        return names ? [scope.fail(origin, false), [toUnknown(origin)]] : [scope, segments];
    };

// --- [PARAMETERS]

const nameOf = (exp: ParamExp) => exp.param?.value ?? '';
const variableOrigin = (name: string) => Origin.Variable({ name, origins: HashSet.empty() });
const measure = (node: Parameters<typeof calculate>[0], from: Scope, frame: Frame): readonly [Scope, Option.Option<bigint>] => {
    const [scope, integer] = calculate(node, from, {
        text: (word, current) => {
            const [next, tokens] = expandWord(word, current, frame);
            return [next, tokens.some(isSecret) ? Option.none() : spell(tokens)];
        },
        matches: (word, text, current) => Expansion.of(word, { ...frame, role: 'Pattern', scope: current }).matches(text),
    });
    return Result.match(integer, { onFailure: ({ certain }) => [scope.fail(Origin.Arithmetic(), certain), Option.none()], onSuccess: (value) => [scope, Option.some(value)] });
};
const refer: (exp: ParamExp, scope: Scope, frame: Frame) => readonly [Scope, Parameter] = Match.fn((...[exp]: Parameters<typeof refer>) => exp).pipe(
    Match.withReturnType<readonly [Scope, Parameter]>(),
    Match.when({ nestedParam: { type: 'ParamExp' } }, ({ nestedParam }, _, scope, frame) => {
        const inner = resolve(nestedParam, scope, frame);
        return [inner.scope, Option.match(inner.splice, { onNone: () => inner.value, onSome: (tokens) => inner.value.set(spell(tokens)) })];
    }),
    Match.when({ nestedParam: Match.defined }, ({ nestedParam }, _, scope, { programs }) => [scope, Parameter.unknown([Origin.Substitution({ programs: programs.get(nestedParam) ?? [] })])]),
    Match.whenOr({ excl: true, index: Match.defined }, { excl: true, names: (names: ParNamesOperator) => names !== ParNamesOperator.None }, (exp, _, scope) => [scope, scope.get(nameOf(exp)).toUnknown({ list: true })]),
    Match.when({ excl: true }, (exp, _, scope) => {
        const direct = scope.get(nameOf(exp));
        const target = Option.filter(direct.text, (text) => /^(?:[A-Z_a-z]\w*|\d+|[#*@])$/v.test(text));
        return [scope, Option.match(target, { onNone: () => direct.toUnknown({ list: false }), onSome: (name) => scope.get(name) })];
    }),
    Match.orElse((exp, _, scope) => [scope, scope.get(nameOf(exp))]),
);
const look = (exp: ParamExp, from: Scope, frame: Frame): readonly [Scope, Parameter] => {
    const { isZsh } = from.dialect;
    const [scope, base] = refer(exp, from, frame);
    const mark = exp.index?.type === 'Word' ? Tree.literal(exp.index) : Option.none();
    const spread = Option.flatMap(mark, (text) => Record.get(spreads, text));
    const whole = Scope.identifier.test(nameOf(exp)) && !isZsh ? base.first() : base;
    const readIndexed = (): readonly [Scope, Parameter] => {
        const [next, position] = measure(exp.index, scope, frame);
        return [next, base.index(position, from.dialect)];
    };
    return exp.index === null ? [scope, whole] : Option.match(spread, { onNone: readIndexed, onSome: (isSpread) => [scope, isZsh && !base.list ? base : base.all(isSpread)] });
};
const expandPattern = (pattern: readonly WordPart[] | undefined, carry: Carry, frame: Frame): readonly [Carry, Option.Option<Field>] => {
    const role = roles.Pattern();
    const [scope, tokens] = expandParts(pattern ?? [], carry.scope, { ...frame, role, quoted: false, result: false });
    return [{ ...carry, scope }, pattern === undefined ? Option.none() : Option.some(Field.of(tokens.filter(isWritten), scope.dialect, role.glob))];
};

// --- [OPERATORS]

const keep: Operator = (carry) => carry;
const forget: Operator = (carry) => ({ ...carry, value: carry.value.toUnknown() });
const demand =
    (certain: boolean): Operator =>
    ({ value, scope, splice }, { name }) => ({ value: value.toUnknown(), scope: scope.fail(variableOrigin(name), certain), splice });
const substitute =
    (usesWord: boolean): Operator =>
    ({ value, scope }, { exp, isPlain }, frame) => {
        const [next, tokens] = usesWord ? expandParts(exp.exp?.word?.parts ?? [], scope, { ...frame, result: true }) : [scope, []];
        const empty = usesWord ? Token.Text({ text: '', quoted: frame.quoted, split: false, glob: false, secret: false }) : emit('', scope, frame, exp);
        const replacementValue = splits(scope.dialect, frame, exp) ? value.toUnknown({ list: true }) : value.set(spell(tokens));
        return isPlain ? { value, scope: next, splice: Option.some(tokens.length === 0 ? [empty] : tokens) } : { value: replacementValue, scope: next, splice: Option.none() };
    };
const assign: Operator = ({ value, scope, splice }, { exp, name }, frame) => {
    const [next, tokens] = expandWord(exp.exp?.word, scope, frame);
    const text = spell(tokens);
    const isNamed = Scope.identifier.test(name);
    const isWhole = isNamed && exp.index === null;
    const parameter = isWhole ? Parameter.from(text, value.origins) : next.get(name).toUnknown({ list: true });
    const unnamed = next.dialect.isZsh ? next.withPositional(Option.none()) : next.fail(variableOrigin(name), true);
    return { value: value.set(isWhole ? text : Option.none()), scope: isNamed ? next.set(name, parameter) : unnamed, splice };
};
const test =
    (colon: boolean, { empty = keep, full = keep, doubtful = forget }: { readonly empty?: Operator; readonly full?: Operator; readonly doubtful?: Operator }): Operator =>
    (carry, target, frame) =>
        Option.match(carry.value.isEmpty(colon, carry.scope.dialect), { onNone: () => doubtful, onSome: (isEmpty) => (isEmpty ? empty : full) })(carry, target, frame);
const remove =
    (cut: Parameters<Parameter['remove']>[1]): Operator =>
    (carry, { exp }, frame) => {
        const [next, pattern] = expandPattern(exp.exp?.word?.parts, carry, frame);
        return Option.match(pattern, { onNone: () => next, onSome: (field) => ({ ...next, value: next.value.remove(field, cut) }) });
    };
const support =
    (feature: Parameters<Dialect['supports']>[0], change: (value: Parameter, exp: ParamExp) => Parameter): Operator =>
    ({ value, scope, splice }, { exp }) =>
        scope.dialect.supports(feature) ? { value: change(value, exp), scope, splice } : { value: value.toUnknown(), scope: scope.fail(Origin.Unsupported(), true), splice };
const recase = (change: (text: string) => string) => support('caseModification', (value, exp) => (exp.exp?.word === null ? value.recase(change) : value.toUnknown()));
const defaults = { empty: substitute(true) };
const alternates = { empty: substitute(false), full: substitute(true) };
const demands = { empty: demand(true), doubtful: demand(false) };
const operators: Record<ParExpOperator, Operator> = {
    [ParExpOperator.DefaultUnset]: test(false, defaults),
    [ParExpOperator.DefaultUnsetOrNull]: test(true, defaults),
    [ParExpOperator.AlternateUnset]: test(false, alternates),
    [ParExpOperator.AlternateUnsetOrNull]: test(true, alternates),
    [ParExpOperator.AssignUnset]: test(false, { empty: assign }),
    [ParExpOperator.AssignUnsetOrNull]: test(true, { empty: assign }),
    [ParExpOperator.ErrorUnset]: test(false, demands),
    [ParExpOperator.ErrorUnsetOrNull]: test(true, demands),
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
    const { dialect } = carry.scope;
    const [scope, edges] = Array.mapAccum([exp.slice?.offset ?? null, ...Array.fromNullishOr(exp.slice?.length)], carry.scope, (current, edge) => measure(edge, current, frame));
    const [, end = Option.none()] = edges;
    const isFailed = Option.exists(end, (count) => count < 0n) && (carry.value.list || !dialect.supports('negativeLength'));
    const unknownValue = carry.value.toUnknown({ origins: HashSet.make(Origin.Arithmetic()) });
    const value = Option.match(isFailed ? Option.none() : Option.all(edges), { onNone: () => unknownValue, onSome: (bounds) => carry.value.slice(bounds, Scope.identifier.test(name) ? [] : [scope.name], dialect) });
    return Option.isSome(carry.value.items) && Option.isNone(value.items) ? { ...carry, value: unknownValue, scope: scope.fail(Origin.Arithmetic(), isFailed) } : { ...carry, value, scope };
};
const replace: Operator = (carry, { exp: { repl } }, frame) => {
    const { options, isZsh } = carry.scope.dialect;
    const every = repl?.all === true;
    const [lead, ...rest] = repl?.orig?.parts ?? [];
    const anchor = lead?.type === 'Lit' && (isZsh || !every) ? Option.liftPredicate(lead.value.charAt(0), (mark) => mark === '#' || mark === '%') : Option.none();
    const [searched, pattern] = expandPattern(lead?.type === 'Lit' && Option.isSome(anchor) ? [{ ...lead, value: lead.value.slice(1) }, ...rest] : repl?.orig?.parts, carry, frame);
    const [scope, replacement] = expandWord(repl?.with, searched.scope, frame);
    const put = (match: string) => spell(replacement, ({ text, quoted }) => (options.patsub && !quoted ? text.replaceAll('&', match) : text));
    const places = Option.orElse(anchor, () => (every ? Option.some('/' as const) : Option.none()));
    return { ...searched, scope, value: Option.match(pattern, { onNone: () => searched.value.toUnknown(), onSome: (field) => searched.value.replace(field, places, put) }) };
};
const resolve = (exp: ParamExp, from: Scope, frame: Frame, trail: readonly string[] = []): Carry => {
    const letters = [...exp.modifiers.map(({ value }) => value), ...trail];
    const flags = exp.flags?.value ?? '';
    const [scope, parameter] = look(exp, from, frame);
    const target = { exp, name: nameOf(exp), isPlain: letters.length === 0 && flags === '' && !exp.length && exp.slice === null && exp.repl === null };
    const steps = [...(exp.exp === null ? [] : [operators[exp.exp.op]]), ...(exp.slice === null ? [] : [slice]), ...(exp.repl === null ? [] : [replace])];
    const carry = steps.reduce<Carry>((carried, step) => step(carried, target, frame), { scope, value: exp.isSet ? parameter.exists(scope.dialect) : parameter, splice: Option.none() });
    const modified = letters.reduce((value, letter) => value.modify(letter, carry.scope.get('PWD').text), carry.value);
    const measured = exp.length ? modified.measure() : modified;
    const isPartial = exp.width || exp.rcExpand === 1 || exp.subscripts.length > 0 || (exp.names !== ParNamesOperator.None && !exp.excl);
    const flagged = flags === '' ? Option.some(measured) : measured.flag(flags, frame.quoted);
    return Option.match(isPartial ? Option.none() : flagged, { onNone: () => ({ ...carry, value: carry.value.toUnknown({ list: true }), splice: Option.none() }), onSome: (value) => ({ ...carry, value }) });
};
const render = ({ scope, value }: Carry, exp: ParamExp, frame: Frame): Step => {
    const { role, quoted } = frame;
    const { dialect } = scope;
    const { items, list, spread, origins } = value;
    const isUnset = Option.exists(items, (texts) => !list && texts.length === 0);
    const separator = spread && role.single && dialect.isBash ? Option.some(' ') : Option.map(scope.separators, (characters) => characters.charAt(0));
    const join = (texts: readonly string[], write: (text: string) => Token) => [Option.match(separator, { onNone: () => toUnknown(variableOrigin('IFS')), onSome: (by) => write(texts.join(by)) })];
    const show = (text: string): Token => emit(text, scope, frame, exp);
    const renderItems = (texts: readonly string[]) =>
        Match.value({ quoted, single: role.single, spread, empty: texts.length === 0 }).pipe(
            Match.withReturnType<readonly Token[]>(),
            Match.whenOr({ single: true }, { quoted: true, spread: false, empty: true }, () => join(texts, show)),
            Match.when({ quoted: true, spread: true }, () => [Token.Items({ items: texts, spread })]),
            Match.when({ quoted: true }, () => join(texts, (text) => Token.Items({ items: [text], spread }))),
            Match.orElse(() => Array.intersperse(texts.map(show), Token.Break({ split: splits(dialect, frame, exp) }))),
        );
    const renderItem = ([text]: readonly string[]) => (text === undefined && !quoted && !role.single ? [] : [show(text ?? '')]);
    const tokens = Option.match(items, { onNone: () => [list ? Token.Unknown({ origins, certain: false, isMultiple: !role.single }) : emitUnknown(origins, scope, frame, exp)], onSome: list ? renderItems : renderItem });
    return [dialect.options.nounset && (isUnset || Option.isNone(items)) ? scope.fail(variableOrigin(nameOf(exp)), isUnset) : scope, tokens];
};

// --- [QUOTES]

const control = (character: string) => (character === '?' ? 0x7f : (character.codePointAt(0) ?? 0) & 0x1f);
const forms: Record.ReadonlyRecord<string, (source: string, dialect: Dialect) => Option.Option<string | readonly number[]>> = {
    plain: Option.some,
    caret: (source, { isZsh }) => Option.some(isZsh ? `c${source}` : [control(source)]),
    chord: (source, { isZsh }) => Option.some(isZsh ? [control(source)] : `\\C-${source}`),
    meta: (source, { isZsh }) => Option.some(isZsh ? [0x80 + ((source.codePointAt(0) ?? 0) & 0x7f)] : `\\M-${source}`),
    hex: (source) => Option.some([Number.parseInt(source, 16)]),
    octal: (source) => Option.some([Number.parseInt(source, 8) & 0xff]),
    point: (source, dialect) => {
        const digits = source.slice(1, source.startsWith('u') ? 5 : 9);
        const code = Number.parseInt(digits, 16);
        const rest = source.slice(1 + digits.length);
        const escapeCode = code < 0x1_00_00 ? `u${code.toString(16).toUpperCase().padStart(4, '0')}` : `U${code.toString(16).toUpperCase().padStart(8, '0')}`;
        const character = Option.filter(Option.liftThrowable(globalThis.String.fromCodePoint)(code), String.isWellFormed);
        return Match.value({ isUnicode: dialect.supports('unicode'), converts: code <= 0x7f || dialect.supports('nonAsciiUnicode'), literalUnicode: dialect.supports('literalUnicode') }).pipe(
            Match.withReturnType<Option.Option<string | readonly number[]>>(),
            Match.when({ isUnicode: false }, () => Option.some(`\\${source}`)),
            Match.when({ converts: true }, () => Option.some(Option.match(character, { onNone: () => [0xff], onSome: (text) => `${text}${rest}` }))),
            Match.when({ literalUnicode: true }, () => (dialect.isZsh ? Option.none() : Option.some(`\\${escapeCode}${rest}`))),
            Match.orElse(() => Option.some([0xff])),
        );
    },
    other: (source, { isZsh }) => Option.some(escapes[source] ?? (isZsh ? source : `\\${source}`)),
};
const decode = (value: string, scope: Scope, secret: boolean): Step => {
    const { dialect } = scope;
    const units = Array.fromIterable(value.matchAll(ansi)).flatMap(({ groups }: { readonly groups?: Readonly<Record<string, string | undefined>> | undefined }) =>
        Record.toEntries(groups ?? {}).flatMap(([form, source]) => (source === undefined ? [] : [Option.flatMap(Record.get(forms, form), (decodeForm) => decodeForm(source, dialect))])),
    );
    return Option.match(Option.all(units), {
        onNone: () => [scope.fail(Origin.Bytes(), true), []],
        onSome: (decodedUnits) => {
            const bytes = Bytes.concat(decodedUnits.map((unit) => (String.isString(unit) ? encoder.encode(unit) : Uint8Array.from(unit))));
            const nul = dialect.isZsh ? -1 : bytes.indexOf(0);
            const text = Option.liftThrowable((data: Uint8Array) => decoder.decode(data))(nul === -1 ? bytes : bytes.subarray(0, nul));
            return [scope, [Option.match(text, { onNone: () => toUnknown(Origin.Bytes()), onSome: (content) => quote(content, secret) })]];
        },
    });
};

// --- [WORDS]

const expandTilde = (prefix: string, scope: Scope, next: WordPart | undefined): Option.Option<Step> => {
    const { isZsh } = scope.dialect;
    const user = prefix.slice(1);
    const first = next?.type === 'DblQuoted' ? next.parts[0] : next;
    const opened = first?.type === 'Lit' || (first?.type === 'SglQuoted' && !first.dollar) ? first.value : undefined;
    const home = (of: Option.Option<string>): Step => [isZsh && Option.isSome(of) ? scope.fail(Origin.Home({ user: of }), false) : scope, [toUnknown(Origin.Home({ user: of }))]];
    const expandDirectory = (name: string): Step => {
        const { items, text, origins } = scope.get(name);
        const missing = Option.isSome(items) ? quote(prefix) : Token.Unknown({ origins, certain: true, isMultiple: false });
        return [scope, [Option.match(text, { onNone: () => missing, onSome: (path) => quote(path) })]];
    };
    return Match.value({ open: next !== undefined, isZsh, slashed: opened?.startsWith('/') === true, user }).pipe(
        Match.withReturnType<Option.Option<Step>>(),
        Match.when({ open: true, isZsh: false }, () => Option.none()),
        Match.when({ open: true, slashed: false }, () => Option.some(home(Option.some(user)))),
        Match.when({ user: '' }, () => Option.some(Option.match(scope.get('HOME').text, { onNone: () => home(Option.none()), onSome: (path): Step => [scope, [quote(path)]] }))),
        Match.when({ user: '+' }, () => Option.some(expandDirectory('PWD'))),
        Match.when({ user: '-' }, () => Option.some(expandDirectory('OLDPWD'))),
        Match.when({ user: (name: string) => /^[+\-](?!\d+$)/v.test(name) }, () => Option.some([scope, [quote(prefix)]])),
        Match.orElse(() => Option.some(home(Option.some(user)))),
    );
};
const write = (text: string, { dialect }: Scope, frame: Frame, secret: boolean): readonly Token[] => {
    const { role, quoted, result } = frame;
    const isHeredoc = Option.isSome(role.heredoc);
    const unescaped = Option.contains(role.heredoc, false) ? text : text.replaceAll(isHeredoc ? /\\(?:\n|(?<escaped>[$\\`]))/gv : /\\(?:\n|(?<escaped>["$\\`]))/gv, '$<escaped>');
    const splitEscapes = () =>
        Array.fromIterable(text.matchAll(/\\(?<escaped>[\s\S])|(?<plain>[^\\]+)|\\$/gv)).flatMap(({ groups: { escaped = '\\', plain } = {} }: RegExpExecArray) => {
            const literal = escaped === '\n' ? [] : [quote(escaped, secret)];
            return plain === undefined ? literal : [Token.Text({ text: plain, quoted: false, split: result && splits(dialect, frame), glob: Option.isSome(role.glob), secret })];
        });
    return text === '' || (!quoted && !isHeredoc) ? splitEscapes() : [quote(unescaped, secret)];
};
const expandParts = (parts: readonly WordPart[], from: Scope, frame: Frame): Step => {
    const { role, quoted } = frame;
    const [head] = parts;
    const colons = !quoted && (role.colons || (role.assigns && head?.type === 'Lit' && Scope.assignment.test(head.value)));
    const items = colons ? parts.flatMap((part): readonly WordPart[] => (part.type === 'Lit' ? part.value.split(/(?<=:|^[A-Z_a-z]\w*=)(?=~)/v).map((value) => ({ ...part, value })) : [part])) : parts;
    const trailOf = (index: number): readonly string[] => {
        const part = items[index];
        const next = items[index + 1];
        return from.dialect.isZsh && part?.type === 'ParamExp' && part.short && next?.type === 'Lit' ? Array.fromIterable(next.value.matchAll(/:(?<letter>[&APQacehlq-u])/gvy)).map(([, letter = '']) => letter) : [];
    };
    const [to, tokens] = Array.mapAccum(items, from, (scope, part, index) => {
        const before = items[index - 1];
        const opens = role.tilde && !quoted && (index === 0 || (colons && before?.type === 'Lit' && /(?::|^[A-Z_a-z]\w*=)$/v.test(before.value)));
        const tilde = colons ? /^~[^\/:\\]*/v : /^~[^\/\\]*/v;
        return expandPart(part, scope, frame, { trail: trailOf(index), skip: trailOf(index - 1).length * 2, tilde: opens ? Option.some(tilde) : Option.none(), after: items[index + 1] });
    });
    return [to, tokens.flat()];
};
const expandPart: (part: WordPart, scope: Scope, frame: Frame, position: { readonly trail: readonly string[]; readonly skip: number; readonly tilde: Option.Option<RegExp>; readonly after: WordPart | undefined }) => Step = Match.fn((...[part]: Parameters<typeof expandPart>) => part).pipe(
    Match.withReturnType<Step>(),
    Match.discriminatorsExhaustive('type')({
        Lit: (literal, _, scope, frame, { skip, tilde, after }) => {
            const text = literal.value.slice(skip);
            const secret = frame.secret(literal);
            const prefix = Option.getOrElse(
                Option.flatMapNullishOr(tilde, (form) => form.exec(text)?.[0]),
                () => '',
            );
            const opened = prefix === '' ? Option.none() : expandTilde(prefix, scope, text === prefix ? after : undefined);
            return Option.match(opened, { onNone: () => [scope, write(text, scope, frame, secret)], onSome: ([next, home]) => [next, [...home, ...write(text.slice(prefix.length), scope, frame, secret)]] });
        },
        SglQuoted: (single, _, scope, { quoted, secret }) => {
            const { value, dollar } = single;
            return dollar && !quoted ? decode(value, scope, secret(single)) : [scope, [quote(quoted ? `${dollar ? '$' : ''}'${value}'` : value, secret(single))]];
        },
        DblQuoted: ({ parts }, _, scope, frame) => (parts.length === 0 ? [scope, [quote('')]] : expandParts(parts, scope, { ...frame, quoted: true })),
        ParamExp: (exp, _, scope, frame, { trail }) => {
            const carry = resolve(exp, scope, frame, trail);
            return Option.match(carry.splice, { onNone: () => render(carry, exp, frame), onSome: (tokens) => [carry.scope, tokens] });
        },
        CmdSubst: (node, _, scope, frame) => [scope, [emitUnknown(HashSet.make(Origin.Substitution({ programs: frame.programs.get(node) ?? [] })), scope, frame)]],
        ProcSubst: (node, _, scope, { programs }) => [scope, [toUnknown(Origin.Substitution({ programs: programs.get(node) ?? [] }))]],
        ArithmExp: ({ x }, _, scope, frame) => {
            const [next, value] = measure(x, scope, frame);
            return [next, [Option.match(value, { onNone: () => emitUnknown(HashSet.make(Origin.Arithmetic()), scope, frame), onSome: (integer) => emit(`${integer}`, scope, frame) })]];
        },
        ExtGlob: ({ pattern }, _, scope, { role }) => [scope, [Token.Unknown({ origins: HashSet.make(Origin.Glob({ text: pattern?.value ?? '' })), certain: false, isMultiple: !role.single && Option.isSome(role.glob) })]],
        BraceExp: (_brace, _, scope) => [scope, [Token.Unknown({ origins: HashSet.make(Origin.Braces()), certain: false, isMultiple: true })]],
    }),
);
const expandWord = (word: Word | null | undefined, scope: Scope, frame: Frame): Step => expandParts(word?.parts ?? [], scope, { ...frame, quoted: false, result: false });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Expansion };
