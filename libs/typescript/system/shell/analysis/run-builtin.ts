import { Array, Effect, Iterable, Match, Number, Option, Record, String, Struct } from 'effect';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
import type { AnalysisContext } from '#/analysis/context';
import { ControlFlow } from '#/analysis/control-flow';
import type { Invocation } from '#/analysis/invocation';
import { FieldSplitting } from '#/evaluation/field-splitting';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const escapes: Record.ReadonlyRecord<string, string> = { '\\\\': '\\', '\\a': '\u0007', '\\b': '\b', '\\f': '\f', '\\n': '\n', '\\r': '\r', '\\t': '\t', '\\v': '\v' };
const unsuccessful = Parameter.of('1');

// --- [TYPES] ---------------------------------------------------------------------------

type Assignment = Pick<Effect.Success<ReturnType<AnalysisContext['assign']>>, 'name' | 'naked' | 'apply'>;
type Builtin = (invocation: Invocation, context: AnalysisContext, assigned: ReadonlyMap<CommandWord, Assignment>) => ControlFlow;
type Output = { readonly printed: Option.Option<string>; readonly flow: ControlFlow };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VARIABLES]

const allowed = (scope: Scope, name: string) => Option.map(scope.attributes(name).readonly, (locked) => !locked);
const applyAll = <A>(scope: Scope, targets: readonly A[], apply: (prior: Scope, target: A, index: number) => { readonly scope: Scope; readonly allowed: Option.Option<boolean> }, stop = false) => {
    const start = { scope, allowed: Option.some(true), completed: 0 };
    const assign = (prior: typeof start, target: A, index: number) => {
        const changed = apply(prior.scope, target, index);
        const accepted = Option.contains(prior.allowed, false) || Option.contains(changed.allowed, false) ? Option.some(false) : Option.zipWith(prior.allowed, changed.allowed, (left, right) => left && right);
        const after = stop && Option.isNone(prior.allowed) ? prior.scope.join(changed.scope) : changed.scope;
        return { scope: after, allowed: accepted, completed: index + 1 };
    };
    return targets.reduce((prior, target, index) => (stop && Option.contains(prior.allowed, false) ? prior : assign(prior, target, index)), start);
};
const write = (scope: Scope, target: string, value?: Parameter) => {
    const selection = scope.select(target);
    const { name, named, subscript } = selection;
    const unresolved = subscript !== undefined && Option.isNone(subscript);
    const next = unresolved ? scope.invalidateVariables() : scope;
    const remove = () => (scope.dialect.isBash && subscript !== undefined ? scope.get(name).without(subscript, scope.dialect) : scope.get(name).toUnknown());
    const clear = () => (subscript === undefined ? scope.unset(name) : next.set(name, remove()));
    const put = (added: Parameter) => (added.list && subscript === undefined ? next.set(name, added) : selection.write(next, added));
    return named ? { scope: value === undefined ? clear() : put(value), allowed: Option.filter(allowed(scope, name), (writable) => !writable || !unresolved) } : { scope, allowed: Option.some(false) };
};
const namesOf = (words: readonly CommandWord[], fallback: readonly string[] = []) => (words.length === 0 ? Option.some(fallback) : Option.all(words.map(Struct.get('text'))));
const store = (scope: Scope, names: Option.Option<readonly string[]>, value: Parameter): Scope => Option.match(names, { onNone: () => scope.invalidateVariables(value), onSome: (targets) => applyAll(scope, targets, (prior, target) => write(prior, target, value)).scope });

// --- [OUTPUT]

const echo = ({ args }: Invocation, context: AnalysisContext): Output => {
    const printed = Option.flatMap(args, (words) => {
        const isBare = words[0] === '-n';
        const operands = isBare ? words.slice(1) : words;
        return operands.some(String.includes('\\')) || operands[0]?.startsWith('-') === true ? Option.none() : Option.some(`${operands.join(' ')}${isBare ? '' : '\n'}`);
    });
    return { printed, flow: ControlFlow.unknownStatus(context) };
};
const formatOutput = (format: string, values: readonly string[]): Option.Option<readonly string[]> => {
    const tokens = format
        .matchAll(/%%|%[Xbdiosux]|\\[\\abfnrtv]|[^%\\]+|[%\\]/gv)
        .map(([token]) => token)
        .toArray();
    const slot = (token: string) => token.startsWith('%') && token !== '%%' && token !== '%';
    const [slots, pattern] = Array.mapAccum(tokens, 0, (index, token) => [index + Number.Number(slot(token)), [token, index] as const]);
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
    return Option.all(
        Array.makeBy(rounds, (round) => {
            const parts = pattern.map(([token, index]) => formatValue(token, values[round * slots + index] ?? ''));
            return Option.map(Option.all(parts), Array.join(''));
        }),
    );
};
const printf = (invocation: Invocation, context: AnalysisContext): Output => {
    const { scope } = context;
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
    const after = mayAssign && !scope.dialect.isPosix ? scope.invalidateVariables() : scope;
    const writes = () =>
        Option.match(target, {
            onNone: () => ControlFlow.unknownStatus(context, after.invalidateVariables()),
            onSome: (name) => {
                const array = scope.dialect.isZsh && scope.get(name).list;
                const stored = write(after, name, array ? Option.match(rounds, { onNone: () => Parameter.unknown([], true), onSome: Parameter.fromItems }) : Parameter.from(output));
                const success = Option.contains(stored.allowed, false) ? stored.allowed : Option.flatMap(output, () => stored.allowed);
                return ControlFlow.decide(success, context.with({ scope: stored.scope }));
            },
        });
    const execute = assigns ? writes : () => ControlFlow.unknownStatus(context, after);
    return { printed: missing || assigns ? Option.some('') : output, flow: missing ? ControlFlow.fail(context, unsuccessful) : execute() };
};

// --- [INPUT]

const read = Effect.fnUntraced(function* (invocation: Invocation, context: AnalysisContext): Effect.fn.Return<Output> {
    const { scope } = context;
    const { dialect } = scope;
    const bound = (...flags: readonly string[]) => invocation.arguments.flags.findLast(Arguments.spells(...flags));
    const option = (flag: string, fallback: string) => {
        const supplied = bound(flag);
        return supplied === undefined ? Option.some(fallback) : (supplied.values[0]?.text ?? Option.none<string>());
    };
    const multiple = invocation.runs('mapfile', 'readarray');
    const arrayFlag = dialect.isZsh ? '-A' : '-a';
    const array = multiple || invocation.hasFlag(arrayFlag);
    const operands = invocation.arguments.operands.map(Struct.get('word'));
    const names = multiple ? namesOf(operands.slice(0, 1), ['MAPFILE']) : namesOf(array && dialect.isBash ? (bound(arrayFlag)?.values ?? []) : operands, [array && dialect.isZsh ? 'reply' : 'REPLY']);
    const numeric = invocation.arguments.flags.filter(Arguments.spells('-u', '-n', ...(multiple ? ['-c', '-O', '-s'] : ['-N']))).map(({ spelling, values: [word] }) => {
        const width = multiple && spelling !== '-u' ? Uint32Array : Int32Array;
        const value = Option.map(word?.text ?? Option.none<string>(), (text) => (/^[+\-]?\d+$/v.test(text.trim()) ? Number.Number(text) : Number.Number.NaN));
        const invalid = Option.exists(value, (n) => n < Number.Number(spelling === '-c') || n !== width.of(n)[0]);
        return { spelling, value, invalid };
    });
    const numbers = new Map(numeric.map(({ spelling, value }) => [spelling, value] as const));
    const descriptor = Option.map(numbers.get('-u') ?? Option.some(0), String.String);
    const delimiter = Option.map(option('-d', '\n'), (text) => Option.getOrElse(Iterable.head(text), () => '\0'));
    const count = numeric.findLast(({ spelling }) => spelling === '-n' || spelling === '-N');
    const exact = count?.spelling === '-N';
    const limit = count?.value ?? Option.some(Infinity);
    const discard = numbers.get('-s') ?? Option.some(0);
    const origin = numbers.get('-O') ?? Option.some(0);
    const invalidArray = multiple && Option.exists(names, ([name = '']) => !Scope.identifier.test(name) || Option.contains(scope.attributes(name).readonly, true));
    const flags = dialect.isPosix ? ['-r'] : ['-d', '-r', '-u', arrayFlag, ...(dialect.isBash ? ['-n', '-N', '-p', '-s', '-e', '-E', '-i'] : [])];
    const known = multiple ? invocation.hasOnlyFlags('-d', '-n', '-O', '-s', '-t', '-u', '-c') : invocation.hasOnlyFlags(...flags);
    const malformed =
        invalidArray ||
        (dialect.isPosix && operands.length === 0) ||
        numeric.some(Struct.get('invalid')) ||
        Option.exists(descriptor, (fd) => context.stdinAt(fd)._tag === 'Closed') ||
        invocation.arguments.flags.some(({ values, spelling }) => values.length === 0 && (multiple ? spelling !== '-t' : ['-u', '-d', '-n', '-N', '-a'].includes(spelling)));
    const selected = malformed ? Option.none<string>() : descriptor;
    const text = yield* Option.match(selected, { onNone: () => Effect.succeedNone, onSome: (fd) => context.read(fd) });
    const input = Parameter.unknown([Origin.Input()], array);
    const raw = invocation.hasFlag('-r');
    const lines = (source: string, end: string, records: number, skip: number) => {
        const trim = invocation.hasFlag('-t') || end === '\0';
        const parts = Iterable.unfold(0, (start) => {
            const boundary = source.indexOf(end, start);
            const next = boundary === -1 ? source.length : boundary + end.length;
            const stop = trim && boundary !== -1 ? boundary : next;
            return start >= source.length ? Option.none() : Option.some([{ start, stop, next }, next] as const);
        });
        const taken = Iterator.from(parts)
            .drop(skip)
            .take(records || Infinity)
            .toArray();
        const fields = () => Option.some(taken.map(({ start, stop }) => source.slice(start, stop)));
        return { consumed: taken.at(-1)?.next ?? source.length, complete: true, fields };
    };
    const line = (source: string, end: string, characters: number) => {
        const tokens = source.matchAll(raw ? /./gsv : /\\.?|[^\\]/gsv);
        const pieces = Iterable.takeWhile(tokens, ([piece]) => exact || piece !== end || (!raw && !dialect.isZsh && end === '\\'));
        const scanned = Iterable.scan(pieces, { character: '', quoted: false, skip: true, next: 0, length: 0 }, ({ length }, { 0: piece, index }) => {
            const quoted = !raw && piece.startsWith('\\');
            const character = quoted ? piece.slice(1) : piece;
            const skip = character === '' || (quoted && character === (dialect.isZsh ? end : '\n')) || (dialect.isBash && character === '\0');
            return { character, quoted, skip, next: index + piece.length, length: length + Number.Number(!skip) };
        });
        const records = Array.fromIterable(Iterable.takeWhile(scanned, ({ length, skip }) => length < characters || (!skip && length === characters)));
        const record = records.filter(({ skip }) => !skip);
        const countMet = record.length === characters;
        const offset = records.at(-1)?.next ?? 0;
        const terminated = !countMet && offset < source.length;
        const consumed = offset + Number.Number(terminated) * end.length;
        const unsplit = exact || (dialect.isBash && !array && operands.length === 0);
        const split = (length: number) => (record.length === 0 ? Option.some([]) : new FieldSplitting(scope).read(record, array ? undefined : length));
        const fields = (length: number) => (unsplit ? Option.some([record.map(Struct.get('character')).join('')]) : split(length));
        return { consumed, fields, complete: countMet || terminated };
    };
    const result = multiple ? Option.map(Option.all([text, delimiter, limit, discard]), ([source, end, records, skip]) => lines(source, end, records, skip)) : Option.map(Option.all([text, delimiter, limit]), ([source, end, characters]) => line(source, end, characters));
    const advanced = context.consume(Option.getOrUndefined(selected), known ? Option.getOrUndefined(result)?.consumed : undefined);
    const assignments = Option.match(names, {
        onNone: () => ({ scope: scope.invalidateVariables(input), allowed: Option.none<boolean>(), completed: 0 }),
        onSome: (targets) => {
            const fields = Option.flatMap(result, (record) => record.fields(targets.length));
            return applyAll(
                scope,
                targets,
                (prior, target, index) => {
                    const values = (pieces: readonly string[]) => {
                        const put = () =>
                            prior.get(target).assign(
                                pieces.map((piece, offset) => [Option.map(origin, (start) => BigInt(start + offset)), Parameter.of(piece)]),
                                dialect,
                            );
                        return multiple && invocation.hasFlag('-O') ? put() : Parameter.fromItems(pieces);
                    };
                    const value = Option.match(fields, { onNone: () => input, onSome: (pieces) => (array ? values(pieces) : Parameter.of(pieces[index] ?? '')) });
                    return write(prior, target, value);
                },
                true,
            );
        },
    });
    const refused = Option.contains(assignments.allowed, false);
    const success = Option.flatMap(result, ({ complete }) => (complete ? assignments.allowed : Option.some(false)));
    const early = refused && dialect.isBash && Option.exists(names, (targets) => assignments.completed < targets.length && scope.select(targets[assignments.completed - 1] ?? '').named);
    const after = advanced.with({ scope: assignments.scope });
    const settled = refused ? ControlFlow.fail(after, early ? Parameter.of('2') : unsuccessful) : ControlFlow.decide(success, after);
    const echoOnly = !multiple && dialect.isZsh && invocation.hasFlag('-e');
    const unknownInput = () => (multiple ? scope.invalidateBindings() : store(scope, names, input));
    const received = known ? settled : ControlFlow.unknownStatus(advanced, echoOnly ? scope : unknownInput());
    const failure = ControlFlow.fail(context, unsuccessful);
    const possible = numeric.some(({ value }) => Option.isNone(value)) ? ControlFlow.join([failure, received]) : received;
    return { printed: dialect.isZsh && invocation.hasFlag('-e', '-E') ? Option.none() : Option.some(''), flow: malformed ? failure : possible };
});

// --- [DECLARATIONS]

const declares =
    (mode: 'declare' | 'export' | 'readonly' | 'local'): Builtin =>
    ({ words: [, ...words] }, context, assigned) => {
        const { scope: from } = context;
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
        const typed = [...modes.keys()].some((letter) => !'FGHIafghiprtx'.includes(letter) && (letter !== 'n' || mode !== 'export'));
        const before = modes.get('T') === true || (mode !== 'export' && modes.get('n') === true) ? from.invalidateVariables() : from;
        const inherit = modes.get('I') === true || dialect.settings.get('localvar_inherit') === true;
        const declaration = (scope: Scope, { name, naked, apply }: Assignment) =>
            scope.declare(name, {
                visibility: local ? 'local' : visibility,
                inherit,
                exported,
                readonly,
                integer: modes.get('i'),
                naked,
                assign: (current, integer) => {
                    const value = apply(arrays && Option.contains(current.isEmpty(false, dialect), true) ? Parameter.fromItems([]) : current, integer);
                    return typed ? value.toUnknown({ list: value.list || arrays }) : value;
                },
            });
        const result = applyAll(before, targets, (scope, word) => {
            const assignment = Option.orElse(Option.fromUndefinedOr(assigned.get(word)), () => Option.map(word.splitAssignment(), ({ name, value }): Assignment => ({ name, naked: Option.isNone(value), apply: (current) => Option.getOrElse(value, () => current) })));
            const savesOptions = local && word.spells('-');
            const invalid = Option.isSome(word.text) ? { scope, allowed: Option.some(false) } : { scope: scope.invalidateVariables(), allowed: Option.none<boolean>() };
            return Option.match(assignment, { onNone: () => (savesOptions ? { scope: scope.localOptions(), allowed: Option.some(true) } : invalid), onSome: (entry) => declaration(scope, entry) });
        });
        const lifted = () =>
            targets.reduce((scope, word) => {
                const entry = assigned.get(word);
                return word.exact || entry === undefined ? scope : scope.set(entry.name, entry.apply(scope.get(entry.name), scope.attributes(entry.name).integer));
            }, from);
        const outside = mode === 'local' && !from.inFunction && !dialect.isZsh;
        const list = modes.get('p') === true || modes.get('f') === true || modes.get('F') === true;
        return Match.value({ outside, list, typed }).pipe(
            Match.when({ outside: true }, () => (dialect.isPosix ? ControlFlow.of('exits', context.with({ scope: from.withStatus(Scope.failed) })) : ControlFlow.fail(context.with({ scope: lifted() }), unsuccessful))),
            Match.when({ list: true }, () => ControlFlow.unknownStatus(context)),
            Match.when({ typed: true }, () => ControlFlow.unknownStatus(context, result.scope)),
            Match.orElse(() => ControlFlow.decide(result.allowed, context.with({ scope: result.scope }))),
        );
    };
const unset: Builtin = (invocation, context) => {
    const { scope } = context;
    const onlyFunctions = invocation.hasFlag('-f');
    const variables = invocation.hasFlag('-v');
    const mayUnsetFunction = scope.dialect.isBash && !variables;
    const names = namesOf(invocation.arguments.operands.map(Struct.get('word')));
    return onlyFunctions && variables
        ? ControlFlow.fail(context, unsuccessful)
        : Option.match(names, {
              onNone: () => ControlFlow.unknownStatus(context, onlyFunctions || mayUnsetFunction ? scope.invalidateBindings() : scope.invalidateVariables()),
              onSome: (targets) => {
                  const result = applyAll(scope, targets, (prior, target) => {
                      const value = prior.get(target);
                      const canForget = mayUnsetFunction && Scope.identifier.test(target) && !value.list && Option.contains(value.isEmpty(false, scope.dialect), true);
                      const cleared = write(prior, target);
                      return onlyFunctions || (canForget && !Option.contains(cleared.allowed, false)) ? { scope: prior.forget([target]), allowed: Option.some(true) } : cleared;
                  });
                  return ControlFlow.decide(result.allowed, context.with({ scope: result.scope }));
              },
          });
};

// --- [OPTIONS]

const configures: Builtin = (invocation, context) =>
    Option.match(invocation.args, {
        onNone: () => ControlFlow.unknownStatus(context),
        onSome: (args) => {
            const { scope } = context;
            const [flags, options] = Array.span(args, String.startsWith('-'));
            const letters = flags.join('');
            const query = invocation.runs('shopt') && !/[su]/v.test(letters);
            const enabled = invocation.runs('setopt') || letters.includes('s');
            const selected = Option.all(options.map((name) => Option.fromUndefinedOr(scope.dialect.settings.get(name))));
            const holds = Option.map(selected, (values) => values.every(Boolean));
            return query ? ControlFlow.decide(holds, context) : ControlFlow.succeed(context, scope.configure(options.map((name) => [name, enabled])));
        },
    });
const set: Builtin = ({ words: [, ...args] }, context) => {
    const { scope } = context;
    const options = Dialect.switches(args.map(({ text }) => Option.getOrElse(text, () => '')));
    const [mark, ...rest] = args.slice(options.length);
    const optionsOnly = mark?.spells('-') === true;
    const disabled = optionsOnly && scope.dialect.isBash ? ['verbose', 'xtrace'] : [];
    const configured = scope.configure([...options.flat(), ...disabled.map((name) => [name, false] as const)]);
    const clears = mark?.spells('--') === true;
    const operands = clears || optionsOnly ? rest : args.slice(options.length);
    const after = clears || operands.length > 0 ? configured.withPositional(CommandWord.positional(operands)) : configured;
    return mark !== undefined && Option.isNone(mark.text) ? ControlFlow.unknownStatus(context, configured.withPositional(Option.none())) : ControlFlow.succeed(context, after);
};

// --- [CONTROL]

const leave =
    (end: 'breaks' | 'continues'): Builtin =>
    ({ args }, context) => {
        const { loops, scope } = context;
        const levels = Option.flatMap(args, ([text = '1']) => Option.liftPredicate(Number.Number(text), (level) => Number.Number.isSafeInteger(level) && level > 0));
        const left = Option.match(levels, { onNone: () => Array.makeBy(loops, Number.increment), onSome: (level) => [Math.max(loops - level + 1, 1)] });
        const stray = ControlFlow.fail(context).route({ nonzero: (failed) => ControlFlow.join([ControlFlow.of('returns', failed), ControlFlow.of('exits', failed)]) });
        const ended = ControlFlow.succeed(context);
        const outside = scope.dialect.isZsh ? stray : ended;
        return loops === 0 ? outside : ended.route({ zero: (next) => ControlFlow.join(left.map((loop) => ControlFlow.of({ _tag: end, level: loop }, next))) });
    };
const finish =
    (channel: 'returns' | 'exits'): Builtin =>
    (invocation, context) => {
        const { scope } = context;
        const isStray = channel === 'returns' && !context.isReturnAllowed && scope.dialect.isBash && !scope.dialect.options.posix;
        const status = Option.match(invocation.args, {
            onNone: () => Parameter.unknown(),
            onSome: (args) => {
                const text = args[scope.dialect.isBash && args[0] === '--' ? 1 : 0]?.trim();
                const code = text !== undefined && /^[+\-]?\d+$/v.test(text) ? BigInt(text) : undefined;
                const numeric = code === undefined || BigInt.asIntN(64, code) !== code ? '2' : `${BigInt.asUintN(8, code)}`;
                return text === undefined ? scope.status : Parameter.of(scope.dialect.isBash ? numeric : text);
            },
        });
        return isStray ? ControlFlow.fail(context) : ControlFlow.of(channel, context.with({ scope: scope.withStatus(status) }));
    };
const shift: Builtin = (invocation, context) => {
    const { scope } = context;
    const operands = Option.map(invocation.args, (args) => (args[0] === '--' ? args.slice(1) : args));
    const places = Option.flatMap(operands, ([text = '1', ...extra]) => Option.liftPredicate(Number.Number(text), (count) => extra.length === 0 && /^\s*\+?\d+\s*$/v.test(text) && Number.Number.isSafeInteger(count)));
    const rejected = Option.isNone(places) && Option.isSome(invocation.args) && !scope.dialect.isZsh;
    const enough = rejected ? Option.some(false) : Option.zipWith(scope.positional, places, (parameters, count) => count <= parameters.length);
    const isShifted = Option.contains(places, 0) ? Option.some(true) : enough;
    const shifted = scope.withPositional(Option.zipWith(scope.positional, places, (parameters, count) => parameters.slice(count)));
    return ControlFlow.decide(isShifted, context).route({ zero: () => ControlFlow.succeed(context, shifted), nonzero: () => ControlFlow.of(scope.dialect.isPosix ? 'exits' : 'nonzero', context.with({ scope: scope.withStatus(unsuccessful) })) });
};
const test: Builtin = (invocation, context) => {
    const { scope } = context;
    const words = Option.map(invocation.args, (args) => (invocation.runs('[') ? args.slice(0, -1) : args));
    return ControlFlow.decide(
        Option.flatMap(words, (args) => context.script.calculate(args, { scope }).truth),
        context,
    );
};

// --- [DISPATCH]

const changesDirectory: Builtin = (_, context) => ControlFlow.unknownStatus(context, context.scope.set('OLDPWD', context.scope.get('PWD')).set('PWD', Parameter.unknown()));
const variableNames = (invocation: Invocation) => Option.all(invocation.arguments.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
const effects: Record.ReadonlyRecord<string, Builtin> = {
    ':': (_, context) => ControlFlow.succeed(context),
    true: (_, context) => ControlFlow.succeed(context),
    false: (_, context) => ControlFlow.fail(context, unsuccessful),
    test,
    '[': test,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, context) => (invocation.arguments.commands.length > 0 ? ControlFlow.of('exits', context) : ControlFlow.succeed(context.with({ persistent: true }))),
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
    getopts: (invocation, context) => {
        const indeterminate = Parameter.unknown([Origin.Input()]);
        const after = store(context.scope.set('OPTARG', indeterminate).set('OPTIND', indeterminate), variableNames(invocation), indeterminate);
        return ControlFlow.unknownStatus(context, after);
    },
    shift,
};

const runBuiltin = (name: string, invocation: Invocation, context: AnalysisContext, assigned: Parameters<Builtin>[2] = new Map()): Effect.Effect<Output> =>
    Match.value(name).pipe(
        Match.when(Match.is('read', 'mapfile', 'readarray'), () => read(invocation, context)),
        Match.when('echo', () => Effect.succeed(echo(invocation, context))),
        Match.when('printf', () => Effect.succeed(printf(invocation, context))),
        Match.orElse(() => {
            const printed = invocation.runs(':', 'true', 'false', 'test', '[', 'break', 'continue', 'exit', 'return', 'exec', 'shift', 'unset') ? Option.some('') : Option.none<string>();
            const flow = Option.match(Record.get(effects, name), { onNone: () => ControlFlow.unknownStatus(context, store(context.scope, variableNames(invocation), Parameter.unknown())), onSome: (effect) => effect(invocation, context, assigned) });
            return Effect.succeed({ printed, flow });
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBuiltin };
