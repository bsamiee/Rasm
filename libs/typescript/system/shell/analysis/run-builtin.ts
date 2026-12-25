import { Array, Function, Number, Option, Record, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import type { AnalysisContext } from '#/analysis/context';
import { ControlFlow } from '#/analysis/control-flow';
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
type Builtin = (invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: Assigned) => ControlFlow;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTPUT]

const prints: Record.ReadonlyRecord<string, (args: readonly string[]) => Option.Option<string>> = {
    echo: (args) => {
        const isBare = args[0] === '-n';
        const operands = isBare ? args.slice(1) : args;
        return operands.some(String.includes('\\')) || operands[0]?.startsWith('-') === true ? Option.none() : Option.some(`${operands.join(' ')}${isBare ? '' : '\n'}`);
    },
    printf: (args) => {
        const [format = '', ...values] = args[0] === '-v' ? args.slice(2) : args;
        const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/v);
        const slots = tokens.filter((token) => token === '%s').length;
        const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(values.length / slots));
        const [, output] = Array.mapAccum(Array.makeBy(rounds, () => tokens).flat(), 0, (index, token) => (token === '%s' ? [index + 1, values[index] ?? ''] : [index, escapes[token] ?? token]));
        return !format.startsWith('-') && tokens.every((token, index) => index % 2 === 1 || !/[%\\]/v.test(token)) ? Option.some(output.join('')) : Option.none();
    },
};

// --- [VARIABLES]

const declares =
    ({ exports = false, protects = false, isLocalOnly = false }: { readonly exports?: boolean; readonly protects?: boolean; readonly isLocalOnly?: boolean } = {}): Builtin =>
    (invocation, from, _, assigned) => {
        const { dialect } = from;
        const words = invocation.words.slice(1);
        const assignments = words.map((word) => Option.orElse(Option.fromUndefinedOr(assigned.get(word)), () => Option.map(word.split(), ({ name, value }): Assignment => ({ name, naked: Option.isNone(value), apply: (current) => Option.getOrElse(value, () => current) }))));
        const flags = Array.zip(words, assignments).flatMap(([{ text }, assignment]) => (Option.isNone(assignment) ? [Option.getOrElse(text, () => '')] : []));
        const has = (letters: RegExp) => flags.some((flag) => letters.test(flag));
        const isExported = exports || invocation.hasFlag('-x');
        const isReadonly = protects || invocation.hasFlag('-r');
        const isLocal = Option.isSome(from.locals) && !exports && !protects && !invocation.hasFlag('-g');
        const isTyped = has(/^[+\-].*[^FGHafghprtx]/v);
        const empty = dialect.isZsh ? Parameter.of('') : Parameter.unset;
        const blank = invocation.hasFlag('-a') ? Parameter.fromItems([]) : empty;
        const listed = Array.zip(words, assignments).reduce((scope, [{ exact }, assignment]) => Option.match(exact ? Option.none() : assignment, { onNone: () => scope, onSome: ({ name, apply }) => scope.set(name, apply(scope.get(name))) }), from);
        const outside = dialect.isPosix ? ControlFlow.of('exits', from.withStatus(Scope.failed)) : ControlFlow.fail(listed);
        const declared = ControlFlow.succeed(
            Array.getSomes(assignments).reduce(
                (scope, { name, naked, apply }) => {
                    const current = scope.get(name);
                    const isBlank = isLocal && !scope.owns(name) ? !naked || !dialect.isPosix : invocation.hasFlag('-a') && Option.contains(current.isEmpty(false, dialect), true);
                    const declaredValue = apply(isBlank ? blank : current);
                    const nextScope = (isLocal ? scope.localize(name) : scope).set(name, isTyped ? Parameter.unknown(declaredValue.origins, invocation.hasFlag('-A')) : declaredValue, isExported || scope.variables.get(name).exported);
                    return isReadonly ? nextScope.protect(name) : nextScope;
                },
                has(/^[^+\-]|^$|[Tn]/v) ? from.havoc() : from,
            ),
        );
        return isLocalOnly && Option.isNone(from.locals) && !dialect.isZsh ? outside : declared;
    };
const store = (scope: Scope, { arguments: args }: Invocation, value: Parameter, implied: readonly string[] = []): Scope => {
    const names = Option.all(args.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
    return Option.match(names, { onNone: () => scope.havoc(), onSome: (operandNames) => [...implied, ...operandNames].reduce((stored, name) => stored.set(name, value), scope) });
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
        return ControlFlow.succeed(Option.match(on, { onNone: () => scope, onSome: (isOn) => scope.configure(names.map((name) => [name, isOn])) }));
    };
const setPositional = (scope: Scope, { words: [, ...args] }: Invocation): Scope => {
    const options = Dialect.switches(args.map(({ text }) => Option.getOrElse(text, () => '')));
    const [mark, ...rest] = args.slice(options.length);
    const configured = scope.configure(options.flat());
    const operands = mark?.spells('--') === true ? rest : args.slice(options.length);
    return mark === undefined ? configured : configured.withPositional(mark.spells('-') ? Option.none() : CommandWord.positional(operands));
};

// --- [CONTROL]

const leave =
    (end: 'breaks' | 'continues'): Builtin =>
    ({ args }, scope, { loops }) => {
        const levels = Option.flatMap(args, ([text = '1']) => Option.liftPredicate(Number.Number(text), (level) => Number.Number.isSafeInteger(level) && level > 0));
        const left = Option.match(levels, { onNone: () => Array.makeBy(loops, Number.increment), onSome: (level) => [Math.max(loops - level + 1, 1)] });
        const stray = ControlFlow.fail(scope).route({ nonzero: (failed) => ControlFlow.join([ControlFlow.of('returns', failed), ControlFlow.of('exits', failed)]) });
        const ended = ControlFlow.succeed(scope);
        const outside = scope.dialect.isZsh ? stray : ended;
        return loops === 0 ? outside : ended.route({ zero: (next) => ControlFlow.join(left.map((loop) => ControlFlow.of(`${end} ${loop}`, next))) });
    };
const finish =
    (channel: 'returns' | 'exits'): Builtin =>
    (invocation, scope, { isReturnAllowed }) => {
        const isStray = channel === 'returns' && !isReturnAllowed && scope.dialect.isBash && !scope.dialect.options.posix;
        const status = invocation.words.length === 1 ? scope.status : Parameter.from(Option.flatMap(invocation.args, Array.head));
        return isStray ? ControlFlow.fail(scope) : ControlFlow.of(channel, scope.withStatus(status));
    };
const shift: Builtin = (invocation, scope) => {
    const places = Option.flatMap(invocation.args, ([text = '1']) => Option.liftPredicate(Number.Number(text), (count) => /^\d+$/v.test(text) && Number.Number.isSafeInteger(count)));
    const isShifted = Option.zipWith(scope.positional, places, (parameters, count) => count <= parameters.length);
    const shifted = scope.withPositional(Option.zipWith(scope.positional, places, (parameters, count) => parameters.slice(count)));
    return ControlFlow.decide(isShifted, scope).route({ zero: () => ControlFlow.succeed(shifted), nonzero: (failed) => ControlFlow.of(scope.dialect.isPosix ? 'exits' : 'nonzero', failed) });
};
const test: Builtin = (invocation, scope, context) => {
    const words = Option.map(invocation.args, (args) => (invocation.runs('[') ? args.slice(0, -1) : args));
    return ControlFlow.decide(
        Option.flatMap(words, (args) => context.calculate(args, scope).truth),
        scope,
    );
};

const succeeds =
    (change: (scope: Scope, invocation: Invocation) => Scope = Function.identity): Builtin =>
    (invocation, scope) =>
        ControlFlow.succeed(change(scope, invocation));
const receives =
    (...implied: readonly string[]): Builtin =>
    (invocation, scope) =>
        ControlFlow.unknownStatus(store(scope, invocation, Parameter.unknown([Origin.Input()]), implied));
const effects: Record.ReadonlyRecord<string, Builtin> = {
    ':': succeeds(),
    true: succeeds(),
    false: (_, scope) => ControlFlow.succeed(scope).negate(),
    test,
    '[': test,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, scope) => (invocation.arguments.commands.length > 0 ? ControlFlow.of('exits', scope) : ControlFlow.unknownStatus(scope)),
    popd: (_, scope) => ControlFlow.unknownStatus(scope.set('PWD', Parameter.unknown())),
    pushd: (_, scope) => ControlFlow.unknownStatus(scope.set('PWD', Parameter.unknown())),
    export: declares({ exports: true }),
    readonly: declares({ protects: true }),
    local: declares({ isLocalOnly: true }),
    declare: declares(),
    typeset: declares(),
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

const runBuiltin = (name: string, invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: Assigned = new Map()): { readonly printed: Option.Option<string>; readonly flow: ControlFlow } => {
    const printed = Option.flatMap(Option.all([Record.get(prints, name), invocation.args]), ([print, args]) => print(args));
    return { printed, flow: Option.match(Record.get(effects, name), { onNone: () => ControlFlow.unknownStatus(store(scope, invocation, Parameter.from(printed))), onSome: (effect) => effect(invocation, scope, context, assigned) }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBuiltin };
