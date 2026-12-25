import { Array, Function, Number, Option, Record, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import type { Context } from '#/analysis/context';
import { Flow } from '#/analysis/flow';
import type { Invocation } from '#/analysis/invocation';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';
import { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const escapes: Record.ReadonlyRecord<string, string> = { '%%': '%', '\\\\': '\\', '\\n': '\n', '\\t': '\t' };

// --- [TYPES] ---------------------------------------------------------------------------

type Assignment = Pick<ReturnType<Context['assign']>, 'name' | 'naked' | 'apply'>;
type Assigned = ReadonlyMap<Invocation['words'][number], Assignment>;
type Builtin = (invocation: Invocation, scope: Scope, context: Context, assigned: Assigned) => Flow;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTPUT]

const prints: Record.ReadonlyRecord<string, (args: readonly string[]) => Option.Option<string>> = {
    echo: (args) => {
        const isBare = args[0] === '-n';
        const shown = isBare ? args.slice(1) : args;
        return shown.some(String.includes('\\')) || shown[0]?.startsWith('-') === true ? Option.none() : Option.some(`${shown.join(' ')}${isBare ? '' : '\n'}`);
    },
    printf: (args) => {
        const [format = '', ...given] = args[0] === '-v' ? args.slice(2) : args;
        const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/v);
        const slots = tokens.filter((token) => token === '%s').length;
        const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(given.length / slots));
        const [, written] = Array.mapAccum(Array.makeBy(rounds, () => tokens).flat(), 0, (at, token) => (token === '%s' ? [at + 1, given[at] ?? ''] : [at, escapes[token] ?? token]));
        return !format.startsWith('-') && tokens.every((token, at) => at % 2 === 1 || !/[%\\]/v.test(token)) ? Option.some(written.join('')) : Option.none();
    },
};

// --- [VARIABLES]

const declares: Builtin = ({ name: variant, words: [, ...words] }, from, _, assigned) => {
    const { dialect } = from;
    const named = words.map((word) => Option.orElse(Option.fromUndefinedOr(assigned.get(word)), () => Option.map(word.split(), ({ name, value }): Assignment => ({ name, naked: Option.isNone(value), apply: (current) => Option.getOrElse(value, () => current) }))));
    const flags = Array.zip(words, named).flatMap(([{ text }, assignment]) => (Option.isNone(assignment) ? [Option.getOrElse(text, () => '')] : []));
    const has = (letters: RegExp) => flags.some((flag) => letters.test(flag));
    const isExported = Option.contains(variant, 'export') || has(/^-[^\-]*x/v);
    const isLocal = Option.isSome(from.locals) && !Option.exists(variant, (name) => name === 'export' || name === 'readonly') && !has(/g/v);
    const isTyped = has(/^[+\-].*[^FGHafghprtx]/v);
    const empty = dialect.isZsh ? Parameter.of('') : Parameter.unset;
    const blank = has(/a/v) ? Parameter.listed([]) : empty;
    return Flow.succeed(
        Array.getSomes(named).reduce(
            (scope, { name, naked, apply }) => {
                const current = scope.get(name);
                const isBlank = isLocal ? !dialect.isPosix : has(/a/v) && Option.contains(current.isEmpty(false, dialect), true);
                const kept = naked && isBlank ? blank : apply(isLocal && !naked ? blank : current);
                return (isLocal ? scope.localize(name) : scope).set(name, isTyped ? Parameter.unknown(kept.origins, has(/A/v)) : kept, isExported || scope.variables.get(name).exported);
            },
            has(/^[^+\-]|^$|[Tn]/v) ? from.havoc() : from,
        ),
    );
};
const store = (scope: Scope, { arguments: args }: Invocation, value: Parameter, implied: readonly string[] = []): Scope => {
    const names = Option.all(args.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
    return Option.match(names, { onNone: () => scope.havoc(), onSome: (given) => [...implied, ...given].reduce((stored, name) => stored.set(name, value), scope) });
};
const unset = (scope: Scope, invocation: Invocation): Scope => {
    const clear = (cleared: Scope, name: string) => cleared.set(name.replace(/\[.*/sv, ''), name.includes('[') ? Parameter.unknown([], true) : Parameter.unset);
    const isFunction = (name: string) => scope.dialect.isBash && !invocation.has('-v') && Option.exists(scope.get(name).items, Array.isReadonlyArrayEmpty);
    return Option.match(Option.all(invocation.arguments.operands.map(({ word }) => word.text)), { onNone: () => scope.havoc(), onSome: (names) => (invocation.has('-f') && !invocation.has('-v') ? scope.forget(names) : names.reduce(clear, scope.forget(names.filter(isFunction)))) });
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
    return mark === undefined ? configured : configured.position(mark.spells('-') ? Option.none() : CommandWord.positional(operands));
};

// --- [CONTROL]

const leave =
    (channel: 'breaks' | 'continues'): Builtin =>
    (_, scope, { breakable }) => {
        const outside = scope.dialect.isZsh ? Flow.of(channel, scope.exited(Parameter.unknown())) : Flow.succeed(scope);
        return breakable ? Flow.of(channel, scope.exited(Parameter.of('0'))) : outside;
    };
const finish =
    (channel: 'returns' | 'exits'): Builtin =>
    (invocation, scope, { called }) => {
        const isStray = channel === 'returns' && !called && scope.dialect.isBash && !scope.dialect.options.posix;
        const status = invocation.words.length === 1 ? scope.status : Parameter.from(Option.flatMap(invocation.args, Array.head));
        return isStray ? Flow.fail(scope) : Flow.of(channel, scope.exited(status));
    };
const shift: Builtin = (invocation, scope) => {
    const places = Option.flatMap(invocation.args, ([written = '1']) => Option.liftPredicate(Number.Number(written), (count) => /^\d+$/v.test(written) && Number.Number.isSafeInteger(count)));
    const isShifted = Option.zipWith(scope.positional, places, (given, count) => count <= given.length);
    const shifted = scope.position(Option.zipWith(scope.positional, places, (given, count) => given.slice(count)));
    const { zero, nonzero } = Flow.decide(isShifted, scope);
    return new Flow({ ...Flow.none, zero: Option.map(zero, ({ status }) => shifted.exited(status)), nonzero });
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
        Flow.either(store(scope, invocation, Parameter.unknown([Origin.Input()]), implied));
const effects: Record.ReadonlyRecord<string, Builtin> = {
    ':': succeeds(),
    true: succeeds(),
    false: (_, scope) => Flow.of('nonzero', scope.exited(Parameter.of('1'))),
    test,
    '[': test,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, scope) => (invocation.arguments.commands.length > 0 ? Flow.of('exits', scope) : Flow.either(scope)),
    popd: (_, scope) => Flow.either(scope.set('PWD', Parameter.unknown())),
    pushd: (_, scope) => Flow.either(scope.set('PWD', Parameter.unknown())),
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

const runBuiltin = (name: string, invocation: Invocation, scope: Scope, context: Context, assigned: Assigned = new Map()): { readonly printed: Option.Option<string>; readonly flow: Flow } => {
    const printed = Option.flatMap(Option.all([Record.get(prints, name), invocation.args]), ([print, args]) => print(args));
    return { printed, flow: Option.match(Record.get(effects, name), { onNone: () => Flow.either(store(scope, invocation, Parameter.from(printed))), onSome: (effect) => effect(invocation, scope, context, assigned) }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBuiltin };
