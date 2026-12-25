import { Array, Function, Number, Option, Record, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import type { AnalysisContext } from '#/analysis/context';
import { Flow } from '#/analysis/flow';
import type { Invocation } from '#/analysis/invocation';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const escapes: Record.ReadonlyRecord<string, string> = { '%%': '%', '\\\\': '\\', '\\n': '\n', '\\t': '\t' };

// --- [TYPES] ---------------------------------------------------------------------------

type Assignment = Pick<ReturnType<AnalysisContext['assign']>, 'name' | 'naked' | 'apply'>;
type Assigned = ReadonlyMap<Invocation['words'][number], Assignment>;
type Builtin = (invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: Assigned) => Flow;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTPUT]

const prints: Record.ReadonlyRecord<string, (args: readonly string[]) => Option.Option<string>> = {
    echo: (args) => {
        const isBare = args[0] === '-n';
        const operands = isBare ? args.slice(1) : args;
        return operands.some(String.includes('\\')) || operands[0]?.startsWith('-') === true ? Option.none() : Option.some(`${operands.join(' ')}${isBare ? '' : '\n'}`);
    },
    printf: (args) => {
        const [format = '', ...given] = args[0] === '-v' ? args.slice(2) : args;
        const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/v);
        const slots = tokens.filter((token) => token === '%s').length;
        const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(given.length / slots));
        const [, written] = Array.mapAccum(Array.makeBy(rounds, () => tokens).flat(), 0, (index, token) => (token === '%s' ? [index + 1, given[index] ?? ''] : [index, escapes[token] ?? token]));
        return !format.startsWith('-') && tokens.every((token, index) => index % 2 === 1 || !/[%\\]/v.test(token)) ? Option.some(written.join('')) : Option.none();
    },
};

// --- [VARIABLES]

const declares: Builtin = ({ name: variant, words: [, ...words] }, from, _, assigned) => {
    const { dialect } = from;
    const named = words.map((word) => Option.orElse(Option.fromUndefinedOr(assigned.get(word)), () => Option.map(word.split(), ({ name, value }): Assignment => ({ name, naked: Option.isNone(value), apply: (current) => Option.getOrElse(value, () => current) }))));
    const flags = Array.zip(words, named).flatMap(([{ text }, assignment]) => (Option.isNone(assignment) ? [Option.getOrElse(text, () => '')] : []));
    const has = (letters: RegExp) => flags.some((flag) => letters.test(flag));
    const isExported = Option.contains(variant, 'export') || has(/^-[^\-]*x/v);
    const isReadonly = Option.contains(variant, 'readonly') || has(/^-[^\-]*r/v);
    const isLocal = Option.isSome(from.locals) && !Option.exists(variant, (name) => name === 'export' || name === 'readonly') && !has(/g/v);
    const isTyped = has(/^[+\-].*[^FGHafghprtx]/v);
    const empty = dialect.isZsh ? Parameter.of('') : Parameter.unset;
    const blank = has(/a/v) ? Parameter.fromItems([]) : empty;
    const listed = Array.zip(words, named).reduce((scope, [{ exact }, assignment]) => Option.match(exact ? Option.none() : assignment, { onNone: () => scope, onSome: ({ name, apply }) => scope.set(name, apply(scope.get(name))) }), from);
    const outside = dialect.isPosix ? Flow.of('exits', from.withStatus(Scope.failed)) : Flow.fail(listed);
    const declared = Flow.succeed(
        Array.getSomes(named).reduce(
            (scope, { name, naked, apply }) => {
                const current = scope.get(name);
                const isBlank = isLocal && !scope.owns(name) ? !naked || !dialect.isPosix : has(/a/v) && Option.contains(current.isEmpty(false, dialect), true);
                const declaredValue = apply(isBlank ? blank : current);
                const written = (isLocal ? scope.localize(name) : scope).set(name, isTyped ? Parameter.unknown(declaredValue.origins, has(/A/v)) : declaredValue, isExported || scope.variables.get(name).exported);
                return isReadonly ? written.protect(name) : written;
            },
            has(/^[^+\-]|^$|[Tn]/v) ? from.havoc() : from,
        ),
    );
    return Option.contains(variant, 'local') && Option.isNone(from.locals) && !dialect.isZsh ? outside : declared;
};
const store = (scope: Scope, { arguments: args }: Invocation, value: Parameter, implied: readonly string[] = []): Scope => {
    const names = Option.all(args.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
    return Option.match(names, { onNone: () => scope.havoc(), onSome: (given) => [...implied, ...given].reduce((stored, name) => stored.set(name, value), scope) });
};
const unset = (scope: Scope, invocation: Invocation): Scope => {
    const clear = (cleared: Scope, name: string) => cleared.set(name.replace(/\[.*/sv, ''), name.includes('[') ? Parameter.unknown([], true) : Parameter.unset);
    const isFunction = (name: string) => scope.dialect.isBash && !invocation.hasFlag('-v') && Option.exists(scope.get(name).items, Array.isReadonlyArrayEmpty);
    return Option.match(Option.all(invocation.arguments.operands.map(({ word }) => word.text)), { onNone: () => scope.havoc(), onSome: (names) => (invocation.hasFlag('-f') && !invocation.hasFlag('-v') ? scope.forget(names) : names.reduce(clear, scope.forget(names.filter(isFunction)))) });
};

// --- [OPTIONS]

const configures =
    (state: (flags: string) => Option.Option<boolean>): Builtin =>
    (invocation, scope) => {
        const args = Option.getOrElse(invocation.args, () => []);
        const names = args.filter((text) => !text.startsWith('-'));
        const on = state(args.filter(String.startsWith('-')).join(''));
        return Flow.succeed(Option.match(on, { onNone: () => scope, onSome: (isOn) => scope.configure(names.map((name) => [name, isOn])) }));
    };
const setPositional = (scope: Scope, { words: [, ...given] }: Invocation): Scope => {
    const options = Dialect.switches(given.map(({ text }) => Option.getOrElse(text, () => '')));
    const [mark, ...rest] = given.slice(options.length);
    const configured = scope.configure(options.flat());
    const operands = mark?.spells('--') === true ? rest : given.slice(options.length);
    return mark === undefined ? configured : configured.withPositional(mark.spells('-') ? Option.none() : CommandWord.positional(operands));
};

// --- [CONTROL]

const leave =
    (end: 'breaks' | 'continues'): Builtin =>
    ({ args }, scope, { loops }) => {
        const levels = Option.flatMap(args, ([written = '1']) => Option.liftPredicate(Number.Number(written), (level) => Number.Number.isSafeInteger(level) && level > 0));
        const left = Option.match(levels, { onNone: () => Array.makeBy(loops, Number.increment), onSome: (level) => [Math.max(loops - level + 1, 1)] });
        const stray = Flow.fail(scope).route({ nonzero: (failed) => Flow.join([Flow.of('returns', failed), Flow.of('exits', failed)]) });
        const ended = Flow.succeed(scope);
        const outside = scope.dialect.isZsh ? stray : ended;
        return loops === 0 ? outside : ended.route({ zero: (next) => Flow.join(left.map((loop) => Flow.of(`${end} ${loop}`, next))) });
    };
const finish =
    (channel: 'returns' | 'exits'): Builtin =>
    (invocation, scope, { isReturnAllowed }) => {
        const isStray = channel === 'returns' && !isReturnAllowed && scope.dialect.isBash && !scope.dialect.options.posix;
        const status = invocation.words.length === 1 ? scope.status : Parameter.from(Option.flatMap(invocation.args, Array.head));
        return isStray ? Flow.fail(scope) : Flow.of(channel, scope.withStatus(status));
    };
const shift: Builtin = (invocation, scope) => {
    const places = Option.flatMap(invocation.args, ([written = '1']) => Option.liftPredicate(Number.Number(written), (count) => /^\d+$/v.test(written) && Number.Number.isSafeInteger(count)));
    const isShifted = Option.zipWith(scope.positional, places, (given, count) => count <= given.length);
    const shifted = scope.withPositional(Option.zipWith(scope.positional, places, (given, count) => given.slice(count)));
    return Flow.decide(isShifted, scope).route({ zero: () => Flow.succeed(shifted), nonzero: (failed) => Flow.of(scope.dialect.isPosix ? 'exits' : 'nonzero', failed) });
};
const test: Builtin = (invocation, scope, context) => {
    const words = Option.map(invocation.args, (args) => (invocation.runs('[') ? args.slice(0, -1) : args));
    return Flow.decide(
        Option.flatMap(words, (given) => context.calculate(given, scope).truth),
        scope,
    );
};

const succeeds =
    (change: (scope: Scope, invocation: Invocation) => Scope = Function.identity): Builtin =>
    (invocation, scope) =>
        Flow.succeed(change(scope, invocation));
const receives =
    (...implied: readonly string[]): Builtin =>
    (invocation, scope) =>
        Flow.unknownStatus(store(scope, invocation, Parameter.unknown([Origin.Input()]), implied));
const effects: Record.ReadonlyRecord<string, Builtin> = {
    ':': succeeds(),
    true: succeeds(),
    false: (_, scope) => Flow.succeed(scope).negate(),
    test,
    '[': test,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, scope) => (invocation.arguments.commands.length > 0 ? Flow.of('exits', scope) : Flow.unknownStatus(scope)),
    popd: (_, scope) => Flow.unknownStatus(scope.set('PWD', Parameter.unknown())),
    pushd: (_, scope) => Flow.unknownStatus(scope.set('PWD', Parameter.unknown())),
    export: declares,
    readonly: declares,
    local: declares,
    declare: declares,
    typeset: declares,
    unset: succeeds(unset),
    set: succeeds(setPositional),
    shopt: configures((flags) => (/[su]/v.test(flags) ? Option.some(flags.includes('s')) : Option.none())),
    setopt: configures(() => Option.some(true)),
    unsetopt: configures(() => Option.some(false)),
    read: receives('REPLY'),
    mapfile: receives('MAPFILE'),
    readarray: receives('MAPFILE'),
    getopts: receives('OPTARG', 'OPTIND'),
    shift,
};

const runBuiltin = (name: string, invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: Assigned = new Map()): { readonly printed: Option.Option<string>; readonly flow: Flow } => {
    const printed = Option.flatMap(Option.all([Record.get(prints, name), invocation.args]), ([print, args]) => print(args));
    return { printed, flow: Option.match(Record.get(effects, name), { onNone: () => Flow.unknownStatus(store(scope, invocation, Parameter.from(printed))), onSome: (effect) => effect(invocation, scope, context, assigned) }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBuiltin };
