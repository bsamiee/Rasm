import { Array, Effect, Function, Iterable, Match, Number, Option, Record, String, Struct } from 'effect';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
import type { AnalysisContext } from '#/analysis/context';
import { ControlFlow } from '#/analysis/control-flow';
import type { Invocation } from '#/analysis/invocation';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { FieldSplitting } from '#/evaluation/split-fields';
import { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const escapes: Record.ReadonlyRecord<string, string> = { '\\\\': '\\', '\\a': '\u0007', '\\b': '\b', '\\f': '\f', '\\n': '\n', '\\r': '\r', '\\t': '\t', '\\v': '\v' };
const unsuccessful = Parameter.of('1');
const binding = /^(?<name>[A-Z_a-z]\w*)(?:\[(?<index>.+)\])?$/sv;

// --- [TYPES] ---------------------------------------------------------------------------

type Assignment = Pick<ReturnType<AnalysisContext['assign']>, 'name' | 'naked' | 'apply'>;
type Builtin = (invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: ReadonlyMap<CommandWord, Assignment>) => ControlFlow;
type Output = { readonly printed: Option.Option<string>; readonly flow: ControlFlow };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VARIABLES]

const allowed = (scope: Scope, name: string) => Option.map(scope.attributes(name).readonly, (locked) => !locked);
const applyAll = <A>(scope: Scope, targets: readonly A[], apply: (prior: Scope, target: A, index: number) => { readonly scope: Scope; readonly allowed: Option.Option<boolean> }, stop = false) => {
    const start = { scope, allowed: Option.some(true) };
    return targets.reduce<typeof start>((prior, target, index) => {
        const changed = apply(prior.scope, target, index);
        const refused = Option.contains(prior.allowed, false);
        const accepted = refused || Option.contains(changed.allowed, false) ? Option.some(false) : Option.zipWith(prior.allowed, changed.allowed, (left, right) => left && right);
        const after = stop && Option.isNone(prior.allowed) ? prior.scope.join(changed.scope) : changed.scope;
        return stop && refused ? prior : { scope: after, allowed: accepted };
    }, start);
};
const write = (scope: Scope, target: string, value: Parameter) => {
    const { name, index } = binding.exec(target)?.groups ?? {};
    const position =
        index === undefined
            ? Option.some(0n)
            : Option.map(
                  Option.liftPredicate(index, (text) => /^-?\d+$/v.test(text)),
                  BigInt,
              );
    const assign = (key: string) => {
        const current = scope.get(key);
        const assigned = !value.list && (index !== undefined || (scope.dialect.isBash && current.list)) ? current.put(position, value, false, scope.dialect) : value;
        return { scope: (Option.isNone(position) ? scope.doubtVariables() : scope).set(key, assigned), allowed: allowed(scope, key) };
    };
    return name === undefined ? { scope, allowed: Option.some(false) } : assign(name);
};
const namesOf = (words: readonly CommandWord[], fallback: readonly string[] = []) => (words.length === 0 ? Option.some(fallback) : Option.all(words.map(Struct.get('text'))));
const store = (scope: Scope, names: Option.Option<readonly string[]>, value: Parameter): Scope => Option.match(names, { onNone: () => scope.doubtVariables(value), onSome: (targets) => applyAll(scope, targets, (prior, target) => write(prior, target, value)).scope });

// --- [OUTPUT]

const echo = ({ args }: Invocation, scope: Scope): Output => {
    const printed = Option.flatMap(args, (words) => {
        const isBare = words[0] === '-n';
        const operands = isBare ? words.slice(1) : words;
        return operands.some(String.includes('\\')) || operands[0]?.startsWith('-') === true ? Option.none() : Option.some(`${operands.join(' ')}${isBare ? '' : '\n'}`);
    });
    return { printed, flow: ControlFlow.unknownStatus(scope) };
};
const formatOutput = (format: string, values: readonly string[]): Option.Option<readonly string[]> => {
    const tokens = format
        .matchAll(/%%|%[Xbdiosux]|\\[\\abfnrtv]|[^%\\]+|[%\\]/gv)
        .map(([token]) => token)
        .toArray();
    const slot = (token: string) => token.startsWith('%') && token !== '%%' && token !== '%';
    const slots = tokens.filter(slot).length;
    const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(values.length / slots));
    const literal = (piece: string) => (piece.startsWith('\\') ? Record.get(escapes, piece) : Option.some(piece));
    const formatValue = (token: string, value: string): Option.Option<string> =>
        Match.value(token).pipe(
            Match.when('%s', () => Option.some(value)),
            Match.when('%b', () => Option.map(Option.all(value.matchAll(/\\.?|[^\\]+/gsv).map(([piece]) => literal(piece))), Array.join(''))),
            Match.when('%', () => Option.none()),
            Match.when('%%', () => Option.some('%')),
            Match.when(slot, () => {
                const radix = token === '%o' ? 8 : 10;
                const base = token === '%x' || token === '%X' ? 16 : radix;
                const numeric = Option.liftPredicate(Number.Number(value), (number) => /^(?:[+\-]?[1-9]\d*|0)?$/v.test(value) && Number.Number.isSafeInteger(number) && (number >= 0 || token === '%d' || token === '%i'));
                return Option.map(numeric, (number) => (token === '%X' ? number.toString(base).toUpperCase() : number.toString(base)));
            }),
            Match.orElse(literal),
        );
    const [, output] = Array.mapAccum(Array.makeBy(rounds, Function.identity), 0, (from) => {
        const [next, parts] = Array.mapAccum(tokens, from, (index, token) => [index + Number.Number(slot(token)), formatValue(token, values[index] ?? '')] as const);
        return [next, Option.map(Option.all(parts), Array.join(''))] as const;
    });
    return Option.all(output);
};
const printf = (invocation: Invocation, scope: Scope): Output => {
    const [format, ...values] = invocation.arguments.operands.map(Struct.get('word'));
    const text = format?.text ?? Option.none();
    const assigns = invocation.hasFlag('-v') && (scope.dialect.isBash || scope.dialect.isZsh);
    const target = invocation.flagValues('-v').at(-1)?.text ?? Option.none();
    const missing = format === undefined || !invocation.hasOnlyFlags(...(assigns ? ['-v'] : []));
    const rounds = Option.flatMap(Option.all([text, Option.all(values.map(Struct.get('text')))]), ([pattern, args]) => formatOutput(pattern, args));
    const output = Option.map(rounds, Array.join(''));
    const writtenConversions = scope.dialect.isZsh ? 'EGXdfginoux' : 'n';
    const mayAssign =
        !missing &&
        Option.isNone(output) &&
        !Option.contains(
            Option.map(text, (pattern) => pattern.matchAll(/%(?:\d+\$)?[\d #'*+\-.]*[hjltz]*[A-Za-z]/gv).some(({ 0: conversion }) => writtenConversions.includes(conversion.slice(-1)))),
            false,
        );
    const after = mayAssign && !scope.dialect.isPosix ? scope.doubtVariables() : scope;
    const writes = () =>
        Option.match(target, {
            onNone: () => ControlFlow.unknownStatus(after.doubtVariables()),
            onSome: (name) => {
                const array = scope.dialect.isZsh && scope.get(name).list;
                const stored = write(after, name, array ? Option.match(rounds, { onNone: () => Parameter.unknown([], true), onSome: Parameter.fromItems }) : Parameter.from(output));
                const success = Option.contains(stored.allowed, false) ? stored.allowed : Option.flatMap(output, () => stored.allowed);
                return ControlFlow.decide(success, stored.scope);
            },
        });
    const execute = assigns ? writes : () => ControlFlow.unknownStatus(after);
    return { printed: missing || assigns ? Option.some('') : output, flow: missing ? ControlFlow.fail(scope, unsuccessful) : execute() };
};

// --- [INPUT]

const read = Effect.fnUntraced(function* (invocation: Invocation, scope: Scope, context: AnalysisContext): Effect.fn.Return<Output> {
    const { dialect } = scope;
    const bound = (...flags: readonly string[]) => invocation.arguments.flags.findLast(Arguments.spells(...flags));
    const option = (flag: string, fallback: string) => (bound(flag) === undefined ? Option.some(fallback) : (bound(flag)?.values[0]?.text ?? Option.none<string>()));
    const arrayFlag = dialect.isZsh ? '-A' : '-a';
    const array = invocation.hasFlag(arrayFlag);
    const operands = invocation.arguments.operands.map(Struct.get('word'));
    const names = namesOf(array && dialect.isBash ? (bound(arrayFlag)?.values ?? []) : operands, [array && dialect.isZsh ? 'reply' : 'REPLY']);
    const descriptor = option('-u', '0');
    const delimiter = Option.map(option('-d', '\n'), (text) => Array.fromIterable(text)[0] ?? '\0');
    const count = bound('-n', '-N')?.spelling;
    const exact = count === '-N';
    const limit = count === undefined ? Option.some(Infinity) : Option.map(option(count, ''), Number.Number);
    const known = dialect.isPosix ? invocation.hasOnlyFlags('-r') : invocation.hasOnlyFlags('-d', '-r', '-u', arrayFlag, ...(dialect.isBash ? ['-n', '-N', '-p', '-s', '-e', '-E', '-i'] : []));
    const malformed =
        (dialect.isPosix && operands.length === 0) ||
        Option.exists(descriptor, (fd) => !/^\d+$/v.test(fd) || context.stdinAt(fd)._tag === 'Closed') ||
        (count !== undefined && Option.exists(limit, (size) => !Number.Number.isSafeInteger(size) || size < 0)) ||
        ['-u', '-d', '-n', '-N', ...(array && dialect.isBash ? [arrayFlag] : [])].some((flag) => bound(flag)?.values.length === 0);
    const selected = malformed ? Option.none<string>() : descriptor;
    const text = yield* Option.match(selected, { onNone: () => Effect.succeedNone, onSome: (fd) => context.read(fd) });
    const input = Parameter.unknown([Origin.Input()], array);
    const raw = invocation.hasFlag('-r');
    const result = Option.map(Option.all([text, delimiter, limit]), ([source, end, size]) => {
        const tokens = source.matchAll(raw ? /./gsv : /\\.?|[^\\]/gsv);
        const records = Iterator.from(Iterable.takeWhile(tokens, ([piece]) => exact || piece !== end || (!raw && !dialect.isZsh && end === '\\')))
            .map(({ 0: piece, index }) => {
                const quoted = !raw && piece.startsWith('\\');
                const character = quoted ? piece.slice(1) : piece;
                const skip = character === '' || (quoted && character === (dialect.isZsh ? end : '\n')) || (dialect.isBash && character === '\0');
                return { character, quoted, skip, next: index + piece.length };
            })
            .toArray();
        const record = records.filter(({ skip }) => !skip).slice(0, size);
        const countMet = record.length === size;
        const offset = records.at(-1)?.next ?? 0;
        const terminated = offset < source.length;
        const consumed = countMet ? (record.at(-1)?.next ?? 0) : offset + Number.Number(terminated) * end.length;
        return { consumed, record, complete: countMet || terminated };
    });
    yield* Option.match(selected, { onNone: () => Effect.void, onSome: (fd) => context.consume(fd, known ? Option.getOrUndefined(Option.map(result, Struct.get('consumed'))) : undefined) });
    const assignments = Option.match(names, {
        onNone: () => ({ scope: scope.doubtVariables(input), allowed: Option.none<boolean>() }),
        onSome: (targets) => {
            const unsplit = exact || (dialect.isBash && !array && operands.length === 0);
            const fields = Option.flatMap(result, ({ record }) => {
                const split = () => (record.length === 0 ? Option.some([]) : new FieldSplitting(scope).read(record, array ? undefined : targets.length));
                return unsplit ? Option.some([record.map(Struct.get('character')).join('')]) : split();
            });
            const value = (index: number) => Option.match(fields, { onNone: () => input, onSome: (pieces) => (array ? Parameter.fromItems(pieces) : Parameter.of(pieces[index] ?? '')) });
            return applyAll(scope, targets, (prior, target, index) => write(prior, target, value(index)), true);
        },
    });
    const refused = Option.contains(assignments.allowed, false);
    const success = refused ? assignments.allowed : Option.flatMap(result, ({ complete }) => (complete ? assignments.allowed : Option.some(false)));
    const echoOnly = dialect.isZsh && invocation.hasFlag('-e');
    const received = known ? ControlFlow.decide(success, assignments.scope) : ControlFlow.unknownStatus(echoOnly ? scope : store(scope, names, input));
    return { printed: dialect.isZsh && invocation.hasFlag('-e', '-E') ? Option.none() : Option.some(''), flow: malformed ? ControlFlow.fail(scope, unsuccessful) : received };
});

// --- [DECLARATIONS]

const declares =
    (mode: 'declare' | 'export' | 'readonly' | 'local'): Builtin =>
    ({ words: [, ...words] }, from, _, assigned) => {
        const { dialect } = from;
        const [flags, operands] = Array.span(words, ({ text }) => Option.exists(text, (word) => /^[+\-][A-Za-z]+$/v.test(word)));
        const modes = new Map(flags.flatMap(({ text }) => Option.toArray(text).flatMap(([sign, ...letters]) => letters.map((letter) => [letter, sign === '-'] as const))));
        const targets = operands[0]?.spells('--') === true ? operands.slice(1) : operands;
        const exported = mode === 'export' ? modes.get('n') !== true : modes.get('x');
        const readonly = mode === 'readonly' ? true : modes.get('r');
        const global = mode === 'declare' && modes.get('g') === true;
        const local = from.inFunction && (mode === 'local' || (mode === 'declare' && !global));
        const visibility = global ? 'global' : 'visible';
        const arrays = modes.get('a') === true || modes.get('A') === true;
        const typed = [...modes.keys()].some((letter) => !'FGHIafghprtx'.includes(letter) && (letter !== 'n' || mode !== 'export'));
        const before = modes.get('T') === true || (mode !== 'export' && modes.get('n') === true) ? from.doubtVariables() : from;
        const inherit = modes.get('I') === true || dialect.settings.get('localvar_inherit') === true;
        const declaration = (scope: Scope, { name, naked, apply }: Assignment) =>
            scope.declare(name, {
                visibility: local ? 'local' : visibility,
                inherit,
                exported,
                readonly,
                naked,
                assign: (current) => {
                    const value = apply(arrays && Option.contains(current.isEmpty(false, dialect), true) ? Parameter.fromItems([]) : current);
                    return typed ? value.toUnknown({ list: value.list || arrays }) : value;
                },
            });
        const result = applyAll(before, targets, (scope, word) => {
            const assignment = Option.orElse(Option.fromUndefinedOr(assigned.get(word)), () => Option.map(word.splitAssignment(), ({ name, value }): Assignment => ({ name, naked: Option.isNone(value), apply: (current) => Option.getOrElse(value, () => current) })));
            const savesOptions = local && word.spells('-');
            const invalid = Option.isSome(word.text) ? { scope, allowed: Option.some(false) } : { scope: scope.doubtVariables(), allowed: Option.none<boolean>() };
            return Option.match(assignment, { onNone: () => (savesOptions ? { scope: scope.localOptions(), allowed: Option.some(true) } : invalid), onSome: (entry) => declaration(scope, entry) });
        });
        const lifted = () =>
            targets.reduce((scope, word) => {
                const entry = assigned.get(word);
                return word.exact || entry === undefined ? scope : scope.set(entry.name, entry.apply(scope.get(entry.name)));
            }, from);
        const outside = mode === 'local' && !from.inFunction && !dialect.isZsh;
        const list = modes.get('p') === true || modes.get('f') === true || modes.get('F') === true;
        return Match.value({ outside, list, typed }).pipe(
            Match.when({ outside: true }, () => (dialect.isPosix ? ControlFlow.of('exits', from.withStatus(Scope.failed)) : ControlFlow.fail(lifted(), unsuccessful))),
            Match.when({ list: true }, () => ControlFlow.unknownStatus(from)),
            Match.when({ typed: true }, () => ControlFlow.unknownStatus(result.scope)),
            Match.orElse(() => ControlFlow.decide(result.allowed, result.scope)),
        );
    };
const unset: Builtin = (invocation, scope) => {
    const onlyFunctions = invocation.hasFlag('-f');
    const variables = invocation.hasFlag('-v');
    const mayUnsetFunction = scope.dialect.isBash && !variables;
    const names = namesOf(invocation.arguments.operands.map(Struct.get('word')));
    return onlyFunctions && variables
        ? ControlFlow.fail(scope, unsuccessful)
        : Option.match(names, {
              onNone: () => ControlFlow.unknownStatus(onlyFunctions || mayUnsetFunction ? scope.havoc() : scope.doubtVariables()),
              onSome: (targets) => {
                  const result = applyAll(scope, targets, (prior, target) => {
                      const { name, index } = binding.exec(target)?.groups ?? {};
                      const value = name === undefined ? Parameter.unset : prior.get(name);
                      const canForget = mayUnsetFunction && index === undefined && !value.list && Option.contains(value.isEmpty(false, scope.dialect), true);
                      const clear = (key: string) => (index === undefined ? prior.unset(key) : write(prior, target, Parameter.unknown()).scope);
                      const cleared = name === undefined ? { scope: prior, allowed: Option.some(false) } : { scope: clear(name), allowed: allowed(prior, name) };
                      return onlyFunctions || (canForget && !Option.contains(cleared.allowed, false)) ? { scope: prior.forget([target]), allowed: Option.some(true) } : cleared;
                  });
                  return ControlFlow.decide(result.allowed, result.scope);
              },
          });
};

// --- [OPTIONS]

const configures: Builtin = (invocation, scope) =>
    Option.match(invocation.args, {
        onNone: () => ControlFlow.unknownStatus(scope),
        onSome: (args) => {
            const [flags, options] = Array.span(args, String.startsWith('-'));
            const letters = flags.join('');
            const query = invocation.runs('shopt') && !/[su]/v.test(letters);
            const enabled = invocation.runs('setopt') || letters.includes('s');
            const selected = Option.all(options.map((name) => Option.fromUndefinedOr(scope.dialect.settings.get(name))));
            const holds = Option.map(selected, (values) => values.every(Boolean));
            return query ? ControlFlow.decide(holds, scope) : ControlFlow.succeed(scope.configure(options.map((name) => [name, enabled])));
        },
    });
const set: Builtin = ({ words: [, ...args] }, scope) => {
    const options = Dialect.switches(args.map(({ text }) => Option.getOrElse(text, () => '')));
    const [mark, ...rest] = args.slice(options.length);
    const optionsOnly = mark?.spells('-') === true;
    const configured = scope.configure(options.flat()).configure(
        optionsOnly && scope.dialect.isBash
            ? [
                  ['verbose', false],
                  ['xtrace', false],
              ]
            : [],
    );
    const clears = mark?.spells('--') === true;
    const operands = clears || optionsOnly ? rest : args.slice(options.length);
    const after = clears || operands.length > 0 ? configured.withPositional(CommandWord.positional(operands)) : configured;
    return mark !== undefined && Option.isNone(mark.text) ? ControlFlow.unknownStatus(configured.withPositional(Option.none())) : ControlFlow.succeed(after);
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
        return loops === 0 ? outside : ended.route({ zero: (next) => ControlFlow.join(left.map((loop) => ControlFlow.of({ _tag: end, level: loop }, next))) });
    };
const finish =
    (channel: 'returns' | 'exits'): Builtin =>
    (invocation, scope, { isReturnAllowed }) => {
        const isStray = channel === 'returns' && !isReturnAllowed && scope.dialect.isBash && !scope.dialect.options.posix;
        const status = invocation.words.length === 1 ? scope.status : Parameter.from(Option.flatMap(invocation.args, Array.head));
        return isStray ? ControlFlow.fail(scope) : ControlFlow.of(channel, scope.withStatus(status));
    };
const shift: Builtin = (invocation, scope) => {
    const operands = Option.map(invocation.args, (args) => (args[0] === '--' ? args.slice(1) : args));
    const places = Option.flatMap(operands, ([text = '1', ...extra]) => Option.liftPredicate(Number.Number(text), (count) => extra.length === 0 && /^\s*\+?\d+\s*$/v.test(text) && Number.Number.isSafeInteger(count)));
    const rejected = Option.isNone(places) && Option.isSome(invocation.args) && !scope.dialect.isZsh;
    const enough = rejected ? Option.some(false) : Option.zipWith(scope.positional, places, (parameters, count) => count <= parameters.length);
    const isShifted = Option.contains(places, 0) ? Option.some(true) : enough;
    const shifted = scope.withPositional(Option.zipWith(scope.positional, places, (parameters, count) => parameters.slice(count)));
    return ControlFlow.decide(isShifted, scope).route({ zero: () => ControlFlow.succeed(shifted), nonzero: (failed) => ControlFlow.of(scope.dialect.isPosix ? 'exits' : 'nonzero', failed.withStatus(unsuccessful)) });
};
const test: Builtin = (invocation, scope, context) => {
    const words = Option.map(invocation.args, (args) => (invocation.runs('[') ? args.slice(0, -1) : args));
    return ControlFlow.decide(
        Option.flatMap(words, (args) => context.calculate(args, scope).truth),
        scope,
    );
};

// --- [DISPATCH]

const receives: Builtin = (invocation, scope) => ControlFlow.unknownStatus(store(scope, namesOf(invocation.arguments.operands.map(Struct.get('word')), ['MAPFILE']), Parameter.unknown([Origin.Input()], true)));
const changesDirectory: Builtin = (_, scope) => ControlFlow.unknownStatus(scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.unknown()));
const variableNames = (invocation: Invocation) => Option.all(invocation.arguments.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
const effects: Record.ReadonlyRecord<string, Builtin> = {
    ':': (_, scope) => ControlFlow.succeed(scope),
    true: (_, scope) => ControlFlow.succeed(scope),
    false: (_, scope) => ControlFlow.fail(scope, unsuccessful),
    test,
    '[': test,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, scope) => (invocation.arguments.commands.length > 0 ? ControlFlow.of('exits', scope) : ControlFlow.succeed(scope)),
    popd: changesDirectory,
    pushd: changesDirectory,
    export: declares('export'),
    readonly: declares('readonly'),
    local: declares('local'),
    declare: declares('declare'),
    typeset: declares('declare'),
    unset,
    set,
    shopt: configures,
    setopt: configures,
    unsetopt: configures,
    mapfile: receives,
    readarray: receives,
    getopts: (invocation, scope) => {
        const indeterminate = Parameter.unknown([Origin.Input()]);
        const after = store(scope.set('OPTARG', indeterminate).set('OPTIND', indeterminate), variableNames(invocation), indeterminate);
        return ControlFlow.unknownStatus(after);
    },
    shift,
};

const runBuiltin = (name: string, invocation: Invocation, scope: Scope, context: AnalysisContext, assigned: Parameters<Builtin>[3] = new Map()): Effect.Effect<Output> =>
    Match.value(name).pipe(
        Match.when('read', () => read(invocation, scope, context)),
        Match.when('echo', () => Effect.succeed(echo(invocation, scope))),
        Match.when('printf', () => Effect.succeed(printf(invocation, scope))),
        Match.orElse(() => Effect.succeed({ printed: Option.none(), flow: Option.match(Record.get(effects, name), { onNone: () => ControlFlow.unknownStatus(store(scope, variableNames(invocation), Parameter.unknown())), onSome: (effect) => effect(invocation, scope, context, assigned) }) })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBuiltin };
