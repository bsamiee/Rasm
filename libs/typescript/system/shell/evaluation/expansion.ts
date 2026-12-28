import { Array, Bytes, Data, HashSet, Iterable, Match, Option, Predicate, Record, Redacted, Result, String, Struct } from 'effect';
import { type CmdSubst, type DblQuoted, type ParamExp, ParExpOperator, ParNamesOperator, type ProcSubst, type Word, type WordPart } from 'sh-syntax';
import { calculate } from '#/evaluation/calculate';
import { expandBraces } from '#/evaluation/expand-braces';
import { Field } from '#/evaluation/field';
import { FieldSplitting } from '#/evaluation/field-splitting';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const escapes: Record.ReadonlyRecord<string, string> = { a: '\u0007', b: '\b', e: '\u001B', E: '\u001B', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\', "'": "'", '"': '"', '?': '?' };
const ansi = /\\(?:c(?<caret>[\s\S])|C-(?<chord>[\s\S])|M-(?<meta>[\s\S])|x(?<hex>[\dA-Fa-f]{1,2})|(?<point>[Uu][\dA-Fa-f]+)|(?<octal>[0-7]{1,3})|(?<other>[\s\S]))|(?<plain>[^\\]+|\\$)/gv;
const spreads: Record.ReadonlyRecord<string, boolean> = { '@': true, '*': false };
const anchors: Record.ReadonlyRecord<string, Parameters<Parameter['replace']>[1]> = { '#%': 'Whole', '#': 'Prefix', '%': 'Suffix' };

// --- [TYPES] ---------------------------------------------------------------------------

type Token = Parameters<FieldSplitting['expand']>[0][number];
type Step = readonly [Scope, readonly Token[]];
type Segments = ReturnType<FieldSplitting['expand']>['fields'][number];
type Role = { readonly braces: boolean; readonly split: boolean; readonly single: boolean; readonly sole: boolean; readonly tilde: boolean; readonly colons: boolean; readonly assigns: boolean; readonly heredoc: Option.Option<boolean>; readonly glob: Parameters<typeof Field.of>[2] };
type Reading = { readonly split: (node: Word | DblQuoted) => Option.Option<Word>; readonly secret: (part: WordPart) => boolean; readonly programs?: (body: CmdSubst | ProcSubst, scope: Scope, conditional?: boolean) => { readonly labels: readonly string[]; readonly scope: Scope; readonly text?: Option.Option<string> } };
type Frame = Reading & { readonly role: Role; readonly quoted: boolean; readonly result: boolean; readonly conditional?: boolean };
type Carry = ReturnType<Scope['select']> & { readonly scope: Scope; readonly splice?: readonly Token[] };
type Operator = (carry: Carry, exp: ParamExp, frame: Frame) => Carry;

class Expansion extends Data.Class<{ readonly fields: readonly Field[]; readonly exact: boolean; readonly errors: Scope['errors']; readonly scope: Scope }> {
    private constructor(scope: Scope, fields: readonly Field[], settled = true, sole = false) {
        const exact = settled && fields.every(({ unmatched }) => Option.isNone(unmatched));
        const unmatched = fields.flatMap(({ globError }) => Option.toArray(globError)).map((origin) => ({ origin, certain: false }));
        const ambiguous = sole && (!exact || fields.length !== 1) ? [{ origin: Origin.Ambiguous(), certain: exact }] : [];
        const errors = scope.hasFailed ? scope.errors : [...scope.errors, ...unmatched, ...ambiguous];
        const failed = errors.some(Struct.get('certain'));
        super({ fields: failed ? [] : fields, exact: failed || exact, errors, scope: scope.recover() });
    }

    static of(word: Word, { role: name, scope, ...reading }: Reading & { readonly role: keyof typeof roles; readonly scope: Scope }): Expansion {
        const { dialect } = scope;
        const role = roles[name](dialect);
        const frame: Frame = { ...reading, role, quoted: Option.isSome(role.heredoc), result: false };
        const braced = role.braces ? reading.split(word) : Option.none();
        const isBraced = dialect.isZsh && Option.exists(braced, ({ parts }) => parts.some((part) => part.type === 'BraceExp'));
        const opaque = (after: Scope) => new Expansion(after, [Field.unknown(Origin.Braces())], false, role.sole);
        return Option.match(role.braces ? expandBraces(word, { dialect, split: reading.split }, braced) : Option.some([word.parts]), {
            onNone: () => opaque(scope.recover()),
            onSome: (alternatives) => {
                const [after, words] = Array.mapAccum(alternatives, scope.recover(), (from, parts) => {
                    const [to, tokens] = expandParts(parts, from, frame);
                    const splitResult = role.single ? { fields: [tokens.filter(isWritten)], exact: true } : new FieldSplitting(to).expand(tokens, parts);
                    const drafts: readonly Segments[] = isBraced && splitResult.fields.length === 0 ? [[]] : splitResult.fields;
                    const [last, fields] = Array.mapAccum(drafts, to, (current, segments) => finish(current, segments, role));
                    const isScattered = isBraced && tokens.some((token) => 'items' in token && token.items.length > 1);
                    return [last, { exact: splitResult.exact, isScattered, fields }] as const;
                });
                return words.some(Struct.get('isScattered')) ? opaque(after) : new Expansion(after, words.flatMap(Struct.get('fields')), words.every(Struct.get('exact')), role.sole);
            },
        });
    }

    static calculate(node: Parameters<typeof calculate>[0], { scope, ...reading }: Reading & { readonly scope: Scope }): Expansion {
        const [after, integer] = measure(node, scope.recover(), { ...reading, role: operand, quoted: false, result: false });
        const field = Option.match(integer, { onNone: () => Field.unknown(Origin.Arithmetic()), onSome: (value) => Field.known(`${value}`) });
        return new Expansion(after, [field]);
    }

    get failed(): Option.Option<Origin> {
        return Option.map(Array.findFirst(this.errors, Struct.get('certain')), Struct.get('origin'));
    }

    get text(): Option.Option<string> {
        return Predicate.isTupleOf(this.fields, 1) ? this.fields[0].text : Option.none();
    }

    get truth(): Option.Option<boolean> {
        return Option.isSome(this.failed) ? Option.some(false) : Option.map(this.text, (text) => text !== '0');
    }

    get parameter(): Parameter {
        return Parameter.from(this.text, [...this.fields.flatMap(({ origins }) => Array.fromIterable(origins)), ...this.errors.map(Struct.get('origin'))]);
    }

    matches(candidate: string): Option.Option<boolean> {
        return Predicate.isTupleOf(this.fields, 1) ? this.fields[0].matches(candidate) : Option.none();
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

const isWritten = (token: Token): token is Segments[number] => 'origins' in token || ('text' in token && token.text !== '');
const quote = (text: string, secret = false) => ({ text, quoted: true, split: false, glob: false, secret });
const toUnknown = (origin: Origin) => ({ origins: HashSet.make(origin), certain: true, isMultiple: false });
const splits = ({ options }: Dialect, { role, quoted }: Frame, exp?: ParamExp) => role.split && !quoted && (exp?.split === 1 || (options.wordsplit && exp?.split !== 2));
const format = ({ dialect }: Scope, frame: Frame, exp?: ParamExp) => ({ quoted: frame.quoted, split: splits(dialect, frame, exp), glob: !frame.quoted && Option.isSome(frame.role.glob) && (exp?.globSubst === 1 || (dialect.options.globsubst && exp?.globSubst !== 2)), secret: false });
const emitUnknown = (origins: HashSet.HashSet<Origin>, { dialect }: Scope, frame: Frame, exp?: ParamExp) => ({ origins, certain: frame.quoted || frame.role.single, isMultiple: !frame.role.single && splits(dialect, frame, exp) });
const spell = (tokens: readonly Token[]): Option.Option<string> => Option.map(Option.all(tokens.values().map((token) => ('origins' in token || token.secret ? Option.none<string>() : Option.some('text' in token ? token.text : token.items.join(' '))))), Array.join(''));
const fieldOf = (segments: Segments, dialect: Dialect, target: Role['glob']) => {
    const written = ({ text, glob, secret }: Extract<Segments[number], { readonly text: string }>): Field['pieces'][number] => (secret ? { _tag: 'Secret', text: Redacted.make(text) } : { _tag: glob ? 'Glob' : 'Text', text });
    const pieces = segments.map((segment): Field['pieces'][number] => ('origins' in segment ? { _tag: 'Unknown', origins: segment.origins } : written(segment)));
    return Field.of(pieces, dialect, target);
};
const finish = (scope: Scope, segments: Segments, role: Role): readonly [Scope, Field] => {
    const [first] = segments;
    const command = scope.dialect.options.equals && !role.single && first !== undefined && 'text' in first && first.glob && !first.quoted && first.text.startsWith('=') && (first.text.length > 1 || segments.length > 1);
    const resolveName = (): readonly [Scope, Field] => {
        const origin = Origin.Command({ name: Option.map(spell(segments), String.slice(1)) });
        return [scope.fail(origin, false), Field.unknown(origin)];
    };
    return command ? resolveName() : [scope, fieldOf(segments, scope.dialect, role.glob)];
};

// --- [PARAMETERS]

const variableOrigin = (name: string) => Origin.Variable({ name, origins: HashSet.empty() });
const measure = (node: Parameters<typeof calculate>[0], from: Scope, frame: Frame): readonly [Scope, Option.Option<bigint>] => {
    const [scope, integer] = calculate(node, from, {
        text: (word, current) => {
            const [next, tokens] = expandWord(word, current, frame);
            return [next, spell(tokens)];
        },
        matches: (word, subject, current) => {
            const expansion = Expansion.of(word, { ...frame, role: 'Pattern', scope: current });
            const after = [...current.errors, ...expansion.errors].reduce((prior, { origin, certain }) => prior.fail(origin, certain), expansion.scope);
            return [after, Option.flatMap(subject, (text) => expansion.matches(text))];
        },
    });
    return Result.match(integer, { onFailure: ({ certain }) => [scope.fail(Origin.Arithmetic(), certain), Option.none()], onSuccess: (value) => [scope, Option.some(value)] });
};
const parameterOf = (tokens: readonly Token[]) =>
    Parameter.from(
        spell(tokens),
        tokens.values().flatMap((token) => ('origins' in token ? token.origins : [])),
    );
const look: Operator = (carry, { nestedParam, index, excl, names }, frame) => {
    const { scope, name, value } = carry;
    const nested = (part: WordPart) => {
        const expand = () => {
            const [next, tokens] = expandParts([part], scope, { ...frame, role: operand });
            return { ...carry, scope: next, value: parameterOf(tokens) };
        };
        return part.type === 'ParamExp' ? { ...carry, ...Struct.pick(resolve(part, scope, frame), ['scope', 'value']) } : expand();
    };
    const indirect = () => {
        const target = scope.select(Option.getOrElse(value.text, () => ''));
        const valid = Scope.identifier.test(target.name) || /^(?:\d+|[!#$*\-?@])$/v.test(target.name);
        return { ...target, scope, value: valid ? target.value : value.toUnknown({ list: false }) };
    };
    const indexed = (subscript: NonNullable<ParamExp['index']>) => {
        const spread = subscript.type === 'Word' ? Option.flatMap(Tree.literal(subscript), (text) => Record.get(spreads, text)) : Option.none();
        const select = () => {
            const [next, position] = measure(subscript, scope, frame);
            return { ...next.select(name, position), scope: next };
        };
        const base = scope.get(name);
        const unknown = () => ({ ...carry, value: base.toUnknown({ list: true }) });
        const all = (many: boolean) => ({ ...carry, value: scope.dialect.isZsh && !base.list ? base : base.all(many, excl) });
        return Option.match(spread, { onNone: excl ? unknown : select, onSome: excl && !scope.dialect.isBash ? unknown : all });
    };
    const reference = () => Option.match(Option.fromNullOr(index), { onNone: () => (excl ? indirect() : carry), onSome: indexed });
    const direct = () => (excl && names !== ParNamesOperator.None ? { ...carry, value: value.toUnknown({ list: true }) } : reference());
    return nestedParam === null ? direct() : nested(nestedParam);
};

// --- [OPERATORS]

const keep: Operator = (carry) => carry;
const forget: Operator = (carry) => ({ ...carry, value: carry.value.toUnknown() });
const demand: Operator = (carry, exp, frame) => {
    const [next] = expandWord(exp.exp?.word, carry.scope, { ...frame, role: operand });
    return { ...carry, scope: next.fail(variableOrigin(carry.name), true) };
};
const substitute: Operator = (carry, exp, frame) => {
    const [scope, tokens] = expandParts(exp.exp?.word?.parts ?? [], carry.scope, { ...frame, result: true });
    return { ...carry, scope, value: parameterOf(tokens), splice: tokens.length === 0 ? [{ ...format(scope, frame, exp), text: '' }] : tokens };
};
const omit: Operator = (carry, exp, frame) => ({ ...carry, value: Parameter.of(''), splice: [{ ...format(carry.scope, frame, exp), text: '' }] });
const assign: Operator = (carry, exp, frame) => {
    const { name, write } = carry;
    const [next, tokens] = expandWord(exp.exp?.word, carry.scope, { ...frame, role: roles.Assignment() });
    const value = parameterOf(tokens);
    const writeVariable = () => {
        const { readonly } = next.attributes(name);
        const written = write(next, value);
        return Option.contains(readonly, false) ? written : written.fail(variableOrigin(name), Option.isSome(readonly));
    };
    const named = Scope.identifier.test(name);
    const unnamed = () => (next.dialect.isZsh ? next.withPositional(Option.none()) : next.fail(variableOrigin(name), true));
    const scope = next.hasFailed ? next : (named ? writeVariable : unnamed)();
    return { ...carry, value: named ? value : value.toUnknown(), scope };
};
const test = (colon: boolean, empty: Operator, full: Operator = keep) => ({ colon, empty, full });
const remove =
    (cut: Parameters<Parameter['remove']>[1]): Operator =>
    (carry, exp, frame) => {
        const role = roles.Pattern();
        const [scope, tokens] = expandParts(exp.exp?.word?.parts ?? [], carry.scope, { ...frame, role, quoted: false, result: false });
        const pattern = fieldOf(tokens.filter(isWritten), scope.dialect, role.glob);
        return { ...carry, scope, value: carry.value.remove(pattern, cut) };
    };
const support =
    (feature: Parameters<Dialect['supports']>[0], change: (value: Parameter, exp: ParamExp) => Parameter): Operator =>
    (carry, exp) =>
        carry.scope.dialect.supports(feature) ? { ...carry, value: change(carry.value, exp) } : { ...carry, value: carry.value.toUnknown(), scope: carry.scope.fail(Origin.Unsupported(), true) };
const recase = (change: (text: string) => string) => support('caseModification', (value, exp) => (exp.exp?.word === null ? value.recase(change) : value.toUnknown()));
const operators: Record<ParExpOperator, Operator | ReturnType<typeof test>> = {
    [ParExpOperator.DefaultUnset]: test(false, substitute),
    [ParExpOperator.DefaultUnsetOrNull]: test(true, substitute),
    [ParExpOperator.AlternateUnset]: test(false, omit, substitute),
    [ParExpOperator.AlternateUnsetOrNull]: test(true, omit, substitute),
    [ParExpOperator.AssignUnset]: test(false, assign),
    [ParExpOperator.AssignUnsetOrNull]: test(true, assign),
    [ParExpOperator.ErrorUnset]: test(false, demand),
    [ParExpOperator.ErrorUnsetOrNull]: test(true, demand),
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
const slice: Operator = (carry, exp, frame) => {
    const { name } = carry;
    const { dialect } = carry.scope;
    const [scope, edges] = Array.mapAccum([exp.slice?.offset ?? null, ...Array.fromNullishOr(exp.slice?.length)], carry.scope, (current, edge) => measure(edge, current, frame));
    const [, end = Option.none()] = edges;
    const isFailed = Option.exists(end, (count) => count < 0n) && ((!dialect.isZsh && carry.value.list) || !dialect.supports('negativeLength'));
    const unknownValue = carry.value.toUnknown({ origins: HashSet.make(Origin.Arithmetic()) });
    const zero = name === '@' || name === '*' ? Option.some(scope.name) : Option.none();
    const value = Option.match(isFailed ? Option.none() : Option.all(edges), { onNone: () => unknownValue, onSome: (bounds) => carry.value.slice(bounds, zero, dialect) });
    return Option.isSome(carry.value.items) && Option.isNone(value.items) ? { ...carry, value: unknownValue, scope: scope.fail(Origin.Arithmetic(), isFailed) } : { ...carry, value, scope };
};
const replace: Operator = (carry, { repl }, frame) => {
    const { dialect } = carry.scope;
    const { options, isZsh } = dialect;
    const every = repl?.all === true;
    const parts = repl?.orig?.parts ?? [];
    const [lead, ...rest] = parts;
    const lexicalAnchor = isZsh && lead?.type === 'Lit' ? (/^(?:#%?|%)/v.exec(lead.value)?.[0] ?? '') : '';
    const patternRole = roles.Pattern();
    const [searched, tokens] = expandParts(lexicalAnchor !== '' && lead?.type === 'Lit' ? [{ ...lead, value: lead.value.slice(lexicalAnchor.length) }, ...rest] : parts, carry.scope, { ...frame, role: patternRole, quoted: false, result: false });
    const segments = tokens.filter(isWritten);
    const [first] = segments;
    const expandedAnchor = !isZsh && !every && first !== undefined && 'text' in first && !first.quoted && !first.secret ? (/^[#%]/v.exec(first.text)?.[0] ?? '') : '';
    const search = first !== undefined && 'text' in first && expandedAnchor !== '' ? [{ ...first, text: first.text.slice(1) }, ...segments.slice(1)] : segments;
    const pattern = fieldOf(search, dialect, patternRole.glob);
    const [scope, replacement] = expandWord(repl?.with, searched, { ...frame, role: operand });
    const compiled = Option.all(
        Iterator.from(Iterable.groupWith(replacement, (left, right) => 'text' in left && 'text' in right && !left.quoted && !right.quoted)).map((group) => {
            const [head] = group;
            const text = spell(group);
            const active = options.patsub && 'text' in head && !head.quoted;
            return Option.map(text, (value) => (match: string) => (active ? value.replaceAll(/\\(?<escaped>[&\\])|&/gv, (_found, escaped?: string) => escaped ?? match) : value));
        }),
    );
    const mode = Record.get(anchors, lexicalAnchor || expandedAnchor).pipe(Option.getOrElse(() => (every ? 'All' : 'First')));
    return { ...carry, scope, value: carry.value.replace(pattern, mode, (match) => Option.map(compiled, (pieces) => pieces.map((piece) => piece(match)).join('')), dialect) };
};
const operate: Operator = (carry, exp, frame) => {
    const { name, scope, value } = carry;
    const operation = exp.exp === null ? keep : operators[exp.exp.op];
    const read = (apply: Operator) => {
        const unset = Option.exists(value.items, Array.isReadonlyArrayEmpty);
        const fails = scope.dialect.options.nounset && !exp.isSet && !value.list && (unset || Option.isNone(value.items));
        const next = fails ? { ...carry, scope: scope.fail(variableOrigin(name), unset) } : carry;
        return next.scope.hasFailed ? next : apply(next, exp, frame);
    };
    const choose = ({ colon, empty, full }: ReturnType<typeof test>) =>
        Option.match(value.isEmpty(colon, scope.dialect), {
            onSome: (missing) => (missing ? empty : full)(carry, exp, frame),
            onNone: () => {
                const selected = (full === keep ? empty : full)(carry, exp, { ...frame, conditional: true });
                const joined = selected.scope.hasFailed ? scope : scope.join(selected.scope);
                const after = selected.scope.errors.slice(scope.errors.length).reduce((current, { origin }) => current.fail(origin, false), joined);
                return { ...carry, scope: after, value: value.toUnknown({ origins: HashSet.union(value.origins, selected.value.origins) }) };
            },
        });
    return 'colon' in operation ? choose(operation) : read(operation);
};
const resolve = (exp: ParamExp, from: Scope, frame: Frame, trail: readonly string[] = []): Carry => {
    const letters = [...exp.modifiers.map(({ value }) => value), ...trail];
    const flags = exp.flags?.value ?? '';
    const initial = { ...from.select(exp.param?.value ?? ''), scope: from };
    const steps = [look, operate, ...(exp.slice === null ? [] : [slice]), ...(exp.repl === null ? [] : [replace])];
    const carry = steps.reduce<Carry>((current, step) => (current.scope.hasFailed ? current : step(current, exp, frame)), initial);
    const partial = exp.width || exp.rcExpand === 1 || exp.subscripts.length > 0 || (exp.names !== ParNamesOperator.None && !exp.excl);
    const plain = !partial && letters.length === 0 && flags === '' && !exp.length && !exp.isSet;
    const { splice, ...result } = carry;
    const base = exp.isSet ? carry.value.exists(carry.scope.dialect) : carry.value;
    const modified = letters.reduce((value, letter) => value.modify(letter, carry.scope.get('PWD').text), base);
    const measured = exp.length ? modified.measure() : modified;
    const flagged = flags === '' ? Option.some(measured) : measured.flag(flags, frame.quoted);
    const unknown = partial || (splice !== undefined && splits(carry.scope.dialect, frame, exp));
    return plain ? carry : { ...result, value: Option.getOrElse(unknown ? Option.none() : flagged, () => carry.value.toUnknown({ list: true })) };
};
const render = ({ scope, value }: Carry, exp: ParamExp, frame: Frame): Step => {
    const { role, quoted } = frame;
    const { dialect } = scope;
    const { items, list, spread, origins } = value;
    const join = (texts: readonly string[], write: (text: string) => Token) => {
        const separator = spread && role.single && dialect.isBash ? Option.some(' ') : Option.map(scope.separators, (characters) => Option.getOrElse(Iterable.head(characters), () => ''));
        const joined = texts.length < 2 ? Option.some(texts[0] ?? '') : Option.map(separator, (by) => texts.join(by));
        return [Option.match(joined, { onNone: () => toUnknown(variableOrigin('IFS')), onSome: write })];
    };
    const style = format(scope, frame, exp);
    const show = (text: string) => ({ ...style, text });
    const joins = dialect.supports('ifsJoin') && style.split && Option.exists(scope.separators, String.isNonEmpty);
    const renderItems = (texts: readonly string[]): readonly Token[] => {
        const single = role.single || (quoted && !spread && texts.length === 0) || (!quoted && joins);
        const group = (values: readonly string[]) => ({ ...style, items: values, spread });
        const multiple = () => (!quoted && texts.length < 2 ? texts.map(show) : [group(texts)]);
        const separate = () => (quoted && !spread ? join(texts, (text) => group([text])) : multiple());
        return single ? join(texts, show) : separate();
    };
    const renderItem = ([text]: readonly string[]) => (text === undefined && !quoted && !role.single ? [] : [show(text ?? '')]);
    const tokens = Option.match(items, { onNone: () => [list ? { origins, certain: false, isMultiple: !role.single } : emitUnknown(origins, scope, frame, exp)], onSome: list ? renderItems : renderItem });
    return [scope, tokens];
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
        const missing = Option.isSome(items) ? quote(prefix) : { origins, certain: true, isMultiple: false };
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
const write = (source: string, { dialect }: Scope, frame: Frame, secret: boolean): readonly Token[] => {
    const { role, quoted, result } = frame;
    const isHeredoc = Option.isSome(role.heredoc);
    const plain = (text: string) => ({ text, quoted: false, split: result && splits(dialect, frame), glob: Option.isSome(role.glob), secret });
    const unquoted = () =>
        source
            .matchAll(/\\(?<escaped>[\s\S])|(?<literal>[^\\]+)|\\$/gv)
            .flatMap(({ groups: { escaped = '\\', literal } = {} }: RegExpExecArray) => {
                const character = escaped === '\n' ? [] : [quote(escaped, secret)];
                return literal === undefined ? character : [plain(literal)];
            })
            .toArray();
    const enclosed = () => (Option.contains(role.heredoc, false) ? source : source.replaceAll(isHeredoc ? /\\(?:\n|(?<escaped>[$\\`]))/gv : /\\(?:\n|(?<escaped>["$\\`]))/gv, '$<escaped>'));
    const content = () => (source.includes('\\') ? unquoted() : [plain(source)]);
    const tokens = () => (quoted || isHeredoc ? [quote(enclosed(), secret)] : content());
    return source === '' ? [] : tokens();
};
const expandParts = (parts: readonly WordPart[], from: Scope, frame: Frame): Step => {
    const { role, quoted } = frame;
    const { isZsh } = from.dialect;
    const [head] = parts;
    const colons = !quoted && (role.colons || (role.assigns && head?.type === 'Lit' && Scope.assignment.test(head.value)));
    const items = colons ? parts.flatMap((part): readonly WordPart[] => (part.type === 'Lit' ? part.value.split(/(?<=:|^[A-Z_a-z]\w*=)(?=~)/v).map((value) => ({ ...part, value })) : [part])) : parts;
    const tilde = colons ? /^~[^\/:\\]*/v : /^~[^\/\\]*/v;
    const groups = Array.unfold({ scope: from, skip: 0, index: 0 }, ({ scope, skip, index }) =>
        scope.hasFailed
            ? Option.none()
            : Option.map(Array.get(items, index), (part) => {
                  const before = items[index - 1];
                  const after = items[index + 1];
                  const opens = role.tilde && !quoted && (index === 0 || (colons && before?.type === 'Lit' && /(?::|^[A-Z_a-z]\w*=)$/v.test(before.value)));
                  const trail = isZsh && part.type === 'ParamExp' && part.short && after?.type === 'Lit' ? Array.fromIterable(after.value.matchAll(/:(?<letter>[&APQacehlq-u])/gvy)).map(([, letter = '']) => letter) : [];
                  const step = expandPart(part, scope, frame, { trail, skip, tilde: opens ? Option.some(tilde) : Option.none(), after });
                  return [step, { scope: step[0], skip: trail.length * 2, index: index + 1 }] as const;
              }),
    );
    return [groups.at(-1)?.[0] ?? from, groups.flatMap(([, tokens]) => tokens)];
};
const expandPart: (part: WordPart, scope: Scope, frame: Frame, position: { readonly trail: readonly string[]; readonly skip: number; readonly tilde: Option.Option<RegExp>; readonly after: WordPart | undefined }) => Step = Match.fn((...[part]: Parameters<typeof expandPart>) => part).pipe(
    Match.withReturnType<Step>(),
    Match.whenOr({ type: 'CmdSubst' }, { type: 'ProcSubst' }, (node, _, from, frame) => {
        const { scope = from, labels = [], text = Option.none<string>() } = frame.programs?.(node, from, frame.conditional) ?? {};
        const origin = Origin.Substitution({ programs: labels });
        const unknown = () => (node.type === 'ProcSubst' ? toUnknown(origin) : emitUnknown(HashSet.make(origin), scope, frame));
        return [scope, [Option.match(text, { onNone: unknown, onSome: (value) => ({ ...format(scope, frame), text: value }) })]];
    }),
    Match.discriminatorsExhaustive('type')({
        Lit: (literal, _, scope, frame, { skip, tilde, after }) => {
            const text = literal.value.slice(skip);
            const secret = frame.secret(literal);
            const prefix = Option.getOrUndefined(tilde)?.exec(text)?.[0] ?? '';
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
            return carry.splice === undefined ? render(carry, exp, frame) : [carry.scope, carry.splice];
        },
        ArithmExp: ({ x }, _, scope, frame) => {
            const [next, value] = measure(x, scope, frame);
            return [next, [Option.match(value, { onNone: () => emitUnknown(HashSet.make(Origin.Arithmetic()), scope, frame), onSome: (integer) => ({ ...format(scope, frame), text: `${integer}` }) })]];
        },
        ExtGlob: ({ pattern }, _, scope, { role }) => [scope, [{ origins: HashSet.make(Origin.Glob({ text: pattern?.value ?? '' })), certain: false, isMultiple: !role.single && Option.isSome(role.glob) }]],
        BraceExp: (_brace, _, scope) => [scope, [{ origins: HashSet.make(Origin.Braces()), certain: false, isMultiple: true }]],
    }),
);
const expandWord = (word: Word | null | undefined, scope: Scope, frame: Frame): Step => expandParts(word?.parts ?? [], scope, { ...frame, quoted: false, result: false });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Expansion };
