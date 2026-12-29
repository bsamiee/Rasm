import { Array, Chunk, Data, Function, Number, Option, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Usage } from '#/programs/usage';

// --- [TYPES] ---------------------------------------------------------------------------

type UsageArgument = Usage['arguments'][number];
type UsageFlag = Usage['flags'][number];
type Bound = { readonly argument: UsageArgument; readonly words: readonly CommandWord[]; readonly isImplied: boolean };
type Occurrence = { readonly spelling: string; readonly declared: Option.Option<UsageFlag>; readonly attached: Option.Option<CommandWord> };
type Reading = Pick<Arguments, 'subcommands' | 'terminatorIndex' | 'ambiguous'> & { readonly usage: Usage; readonly flags: Chunk.Chunk<Arguments['flags'][number]>; readonly operands: Chunk.Chunk<CommandWord>; readonly isEnded: boolean; readonly next: number };
type Source = { readonly from: Data.TaggedEnum<{ Text: { readonly text: Option.Option<string> }; File: { readonly path: Field }; Input: object }>; readonly isShell: boolean; readonly commandName: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] };

class Arguments extends Data.Class<{
    readonly usage: Option.Option<Usage>;
    readonly subcommands: readonly CommandWord[];
    readonly flags: readonly { readonly spellings: UsageFlag['spellings']; readonly spelling: string; readonly word: CommandWord; readonly values: readonly CommandWord[]; readonly alternatives: readonly UsageArgument[]; readonly depth: number }[];
    readonly positional: readonly Bound[];
    readonly extras: readonly CommandWord[];
    readonly terminatorIndex: Option.Option<number>;
    readonly ambiguous: boolean;
    readonly cwd: Field;
}> {
    static readonly supplied = Function.memoize((flags: Arguments['flags']): ReadonlySet<string> => new Set(flags.values().flatMap(({ spelling, spellings }) => [spelling, ...spellings])));
    static readonly spells =
        (...names: readonly string[]) =>
        (flag: Arguments['flags'][number]) =>
            names.includes(flag.spelling) || flag.spellings.some((name) => names.includes(name));

    static parse(usage: Option.Option<Usage>, words: readonly CommandWord[], cwd: Field): Arguments {
        const read = words.reduce<Reading>(bind, { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: Chunk.empty(), operands: Chunk.empty(), terminatorIndex: Option.none(), isEnded: false, ambiguous: false, next: 1 });
        const operands = Chunk.toReadonlyArray(read.operands);
        const bound = { ...Struct.pick(read, ['subcommands', 'terminatorIndex', 'ambiguous']), flags: Chunk.toReadonlyArray(read.flags) };
        const declared = Option.getOrElse(read.usage.operands, () => []).filter(meets(bound, operands.length));
        const suffixes = Array.scanRight(declared, 0, (total, { count }) => total + (count === 'one' ? 1 : 0));
        const [consumed, positional] = Array.mapAccum(declared, 0, (from, argument, index) => {
            const { count } = argument;
            const maximum = { before: Math.max(0, Option.getOrElse(read.terminatorIndex, () => 0) - from), rest: Infinity, optional: 1, one: 1 }[count];
            const size = Number.clamp(operands.length - from - (suffixes[index + 1] ?? 0), { minimum: count === 'one' ? 1 : 0, maximum });
            const isTaken = (word: CommandWord) => !word.spells(...argument.terminators) && (!argument.roles.includes('assignment') || Scope.assignment.test(word.field.prefix));
            const accepted = takeWords(operands, from, size, isTaken);
            return [from + accepted.length, { argument, words: accepted, isImplied: argument.count !== 'rest' || from === 0 }];
        });
        return new Arguments({ ...bound, usage: Option.as(usage, read.usage), positional, extras: operands.slice(consumed), cwd });
    }

    // --- [WORDS]

    readonly operands: readonly { readonly word: CommandWord; readonly roles: UsageArgument['roles'] }[] = [...this.positional.flatMap(({ argument, words }) => words.map((word) => ({ word, roles: argument.roles }))), ...this.extras.map((word) => ({ word, roles: [] }))];
    readonly #accepts = meets(this, this.operands.length);
    readonly #bound: readonly Bound[] = [...this.positional, ...this.flags.flatMap(({ alternatives, values }) => Array.fromNullishOr(alternatives.find(this.#accepts)).map((argument) => ({ argument, words: values, isImplied: true })))];

    readonly folder: Field = this.words('directory').reduce((folder, { field }) => field.resolve(folder), this.cwd);

    get rest(): readonly CommandWord[] {
        return Option.match(this.terminatorIndex, { onNone: () => [], onSome: (count) => this.operands.slice(count).map(Struct.get('word')) });
    }

    readonly input = this.operands.some(({ word, roles }) => (roles.includes('read') && !word.spells('-')) || roles.includes('script') || roles.includes('shell')) ? Option.none<UsageArgument>() : this.#stream('input');
    readonly output = this.#stream('output');

    #stream(side: 'input' | 'output' | 'clears'): Option.Option<UsageArgument> {
        return Option.filter(Option.flatMap(this.usage, Struct.get(side)), this.#accepts);
    }

    collect(...roles: UsageArgument['roles']): readonly { readonly argument: UsageArgument; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return this.#bound.flatMap(({ argument, words }) => (Array.isReadonlyArrayNonEmpty(words) && argument.roles.some((role) => roles.includes(role)) ? [{ argument, words }] : []));
    }

    words(...roles: UsageArgument['roles']): readonly CommandWord[] {
        return this.collect(...roles).flatMap(Struct.get('words'));
    }

    #follow(argument: UsageArgument): readonly CommandWord[] {
        const index = this.positional.findIndex((bound) => bound.argument === argument);
        return index === -1 ? [] : [...this.positional.slice(index + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        const urls = this.words('host').flatMap(({ field }) => (field.prefix.startsWith('file://') ? [field.drop('file://'.length)] : []));
        return [...this.#paths('read', 'execute'), ...urls];
    }

    get writes(): readonly Field[] {
        const paths = this.#paths('write', 'create');
        const suffixes = Array.getSomes(this.words('suffix').values().map(Struct.get('text'))).filter(String.isNonEmpty);
        return [...paths, ...suffixes.flatMap((suffix) => paths.map((path) => backupPath(path, suffix)))];
    }

    readonly deletes = this.#paths('delete');

    #paths(...roles: UsageArgument['roles']): readonly Field[] {
        const isStream = (word: CommandWord) => word.spells('-') && !roles.includes('delete');
        const isRemote = ({ remotes }: UsageArgument, { field }: CommandWord) => remotes && /^[^\/]+:/v.test(field.prefix);
        return this.#bound
            .filter(({ argument }) => argument.roles.some((role) => roles.includes(role)))
            .flatMap(({ argument, words, isImplied }) => {
                const paths = words
                    .filter((word) => !isStream(word) && !isRemote(argument, word))
                    .flatMap((word) => {
                        const path = word.field.resolve(argument.initial ? this.cwd : this.folder);
                        const isKept = roles.includes('delete') && (argument.isKept || (argument.filesOnly && word.field.suffix.endsWith('/')) || Option.exists(word.text, (text) => /(?:^|\/)\.{1,2}\/*$/v.test(text)));
                        return [...(isKept ? [] : [path]), ...(argument.isRecursive ? Option.toArray(path.subtree) : [])];
                    });
                return argument.implicit && isImplied && words.length === 0 ? Option.toArray(this.folder.subtree) : paths;
            });
    }

    readonly host = Option.map(Array.head(this.collect('host', 'container')), ({ words: [host] }) => host);

    get cleared(): Option.Option<Parameter> {
        const clearedValue = Option.map(this.#stream('clears'), ({ roles }) => (roles.includes('unset') ? Parameter.unset : Parameter.unknown()));
        return Option.orElse(clearedValue, () => Option.as(this.host, Parameter.unknown()));
    }

    get environment(): readonly (readonly [name: string, value: Parameter])[] {
        const unset = Array.getSomes(this.words('unset').values().map(Struct.get('text')));
        const assigned = Array.getSomes(
            this.words('assignment')
                .values()
                .map((word) => word.splitAssignment()),
        );
        return [...unset.map((name) => [name, Parameter.unset] as const), ...assigned.flatMap(({ name, value }) => Option.toArray(value).map((parameter) => [name, parameter] as const))];
    }

    // --- [CODE]

    get opaque(): boolean {
        const isUnstated = Option.isNone(Option.flatMap(this.usage, Struct.get('operands')));
        return isUnstated || this.ambiguous || Array.isReadonlyArrayNonEmpty(this.extras) || this.collect('code').length > 0 || (!this.isShell && this.files.length > 0) || Option.exists(this.input, ({ roles }) => roles.includes('code') || (roles.includes('command') && this.commands.length === 0));
    }

    get code(): readonly CommandWord[] {
        return this.words('shell', 'script', 'code', 'variable');
    }

    readonly #placeholders = this.#bound.flatMap(({ argument, words }) => (argument.roles.includes('placeholder') ? [...Option.toArray(argument.placeholders), ...words.flatMap(({ text }) => Option.toArray(Option.filter(text, String.isNonEmpty)).map((token) => new RegExp(RegExp.escape(token), 'v')))] : []));
    readonly commands: readonly (readonly CommandWord[])[] = this.collect('command').map(({ argument, words }) => {
        const input = Origin.Input();
        const patterns = Option.match(argument.placeholders, { onNone: () => this.#placeholders, onSome: (pattern) => [pattern, ...this.#placeholders] });
        const [fed, substitutions] =
            patterns.length === 0
                ? [false, words]
                : Array.mapAccum(words, false, (wasFed, word) => {
                      const source = word.field.pieces.length === 1 ? word.field : Option.match(word.text, { onNone: () => word.field, onSome: Field.known });
                      const { field, isFed } = source.substitute(patterns, input);
                      return [wasFed || isFed, field === source ? word : new CommandWord({ ...word, field })];
                  });
        return argument.isInputAppended && !fed ? [...substitutions, CommandWord.inexact(Field.unknown(input))] : substitutions;
    });

    readonly files: readonly { readonly word: CommandWord; readonly path: Field; readonly operands: readonly CommandWord[] }[] = this.collect('execute').map(({ argument, words: [word, ...operands] }) => ({ word, path: word.field.resolve(this.folder), operands: [...operands, ...this.#follow(argument)] }));
    readonly isShell = Option.exists(this.usage, (usage) => usage.arguments.some(({ roles }) => roles.includes('shell')));

    get sources(): readonly Source[] {
        const scriptArguments = this.collect('script', 'shell').filter(({ words: [word] }) => !word.spells('-'));
        const scriptSources = scriptArguments.map(({ argument, words }): Source => {
            const [commandName, ...operands] = argument.roles.includes('shell') ? this.#follow(argument) : [];
            return { from: { _tag: 'Text', text: Option.map(Option.all(words.map(Struct.get('text'))), Array.join(' ')) }, isShell: argument.roles.includes('shell'), commandName: Option.fromUndefinedOr(commandName), operands };
        });
        const fileSources = this.isShell ? this.files.map(({ word, path, operands }): Source => ({ from: { _tag: 'File', path }, isShell: true, commandName: Option.some(word), operands })) : [];
        const inputSources = Option.toArray(this.input).flatMap(({ roles }): readonly Source[] => (roles.includes('script') || roles.includes('shell') ? [{ from: { _tag: 'Input' }, isShell: roles.includes('shell'), commandName: Option.none(), operands: this.operands.map(({ word }) => word) }] : []));
        return [...scriptSources, ...fileSources, ...inputSources];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPERANDS]

const meets = ({ flags, terminatorIndex }: Pick<Arguments, 'flags' | 'terminatorIndex'>, operandCount: number) => {
    const supplied = Arguments.supplied(flags);
    const isGiven = (names: readonly string[]) => names.some((name) => supplied.has(name) || (name === '--' && Option.isSome(terminatorIndex)));
    return ({ when, unless, only, minimumOperands }: UsageArgument) => minimumOperands <= operandCount && (when.length === 0 || isGiven(when)) && !isGiven(unless) && (only.length === 0 || flags.every(Arguments.spells(...only)));
};
const backupPath = (path: Field, suffix: string) =>
    suffix.includes('*')
        ? Option.match(path.text, {
              onNone: () => Field.unknown(...path.origins),
              onSome: (text) => {
                  const nameStart = text.lastIndexOf('/') + 1;
                  return Field.known(`${text.slice(0, nameStart)}${suffix.replaceAll('*', () => text.slice(nameStart))}`);
              },
          })
        : path.surround({ suffix });
const takeWords = (words: readonly CommandWord[], start: number, count: number, accepts: (word: CommandWord) => boolean) =>
    Array.unfold(start, (index) => {
        const word = words[index];
        return word !== undefined && index < start + count && accepts(word) ? Option.some([word, index + 1] as const) : Option.none();
    });

// --- [FLAGS]

const occurrences = (usage: Usage, word: CommandWord, text: string, undashed: boolean): readonly Occurrence[] => {
    const equals = text.indexOf('=');
    const name = equals === -1 ? text : text.slice(0, equals);
    const exact = equals !== -1 || Option.isSome(word.text);
    const whole = exact && !undashed ? usage.flag(name) : Option.none();
    const cluster = () =>
        Array.unfold<number, Occurrence>(undashed ? 0 : 1, (offset) => {
            const letter = text[offset];
            const short = `-${letter ?? ''}`;
            const declared = usage.flag(short);
            const delimited = text[offset + 1] === '=';
            const takesValue = (flag: UsageFlag) => flag.arity !== 0 && (delimited || flag.arity !== 'delimited');
            const consumes = !undashed && (delimited || Option.exists(declared, takesValue));
            const stops = consumes || (!undashed && Option.isNone(declared));
            const spelling = stops && Option.isNone(declared) && !delimited ? `-${text.slice(offset)}` : short;
            const attached = consumes && (delimited || offset + 1 < text.length || !exact) ? Option.some(word.drop(offset + (delimited ? 2 : 1))) : Option.none();
            return letter === undefined ? Option.none() : Option.some([{ spelling, declared, attached }, stops ? text.length : offset + 1]);
        });
    return name.startsWith('--') || Option.isSome(whole) || (equals !== -1 && name.length === 2) ? [{ spelling: name, declared: whole, attached: equals === -1 ? Option.none() : Option.some(word.drop(equals + 1)) }] : cluster();
};
const bindFlags = (reading: Reading, word: CommandWord, words: readonly CommandWord[], start: number, options: readonly Occurrence[]): Reading => {
    const { usage, subcommands } = reading;
    const partial = Option.isNone(word.text) && options.every(({ attached }) => Option.isNone(attached));
    const [end, flags] = Array.mapAccum(options, { next: start, ambiguous: reading.ambiguous || partial }, ({ next, ambiguous }, { spelling, declared, attached }) => {
        const { spellings, arity } = Option.getOrElse(declared, (): UsageFlag => ({ spellings: [spelling], arity: 'delimited' }));
        const alternatives = usage.value(spellings);
        const terminators = alternatives.flatMap(Struct.get('terminators'));
        const inline = arity === 0 ? [] : Option.toArray(attached);
        const variadic = typeof arity === 'number' && arity < 0;
        const optional = arity === 'optional' && words[next]?.spells('') === true ? 1 : 0;
        const fixed = typeof arity === 'number' ? arity : optional;
        const limit = variadic || arity === 'rest' ? Infinity : fixed;
        const count = inline.length > 0 && arity !== 'rest' ? 0 : limit;
        const following = !variadic && terminators.length === 0 ? words.slice(next, next + count) : takeWords(words, next, count, (candidate) => !candidate.spells(...terminators) && !(variadic && candidate.field.prefix.startsWith('-')));
        const flag = { spellings, spelling, word, values: inline.length === 0 ? following : [...inline, ...following], alternatives, depth: subcommands.length };
        const unresolved = Option.isNone(declared) && inline.length === 0 && Option.exists(Array.get(words, next), ({ text }) => !Option.exists(text, String.startsWith('-')));
        const after = next + following.length;
        const terminated = following.length < count && words[after]?.spells(...terminators) === true;
        return [{ next: terminated ? after + 1 : after, ambiguous: ambiguous || unresolved }, flag];
    });
    return { ...reading, ...end, flags: Chunk.appendAll(reading.flags, Chunk.fromIterable(flags)) };
};
const bind = (reading: Reading, word: CommandWord, index: number, words: readonly CommandWord[]): Reading => {
    const { usage, operands, isEnded, subcommands } = reading;
    const argument = () =>
        Option.match(operands.length === 0 && !isEnded ? Option.flatMap(word.text, (text) => usage.command(text)) : Option.none(), {
            onNone: () => ({ ...reading, operands: Chunk.append(operands, word), isEnded: isEnded || Option.exists(usage.interspersed, (count) => typeof count === 'number' && operands.length >= count) }),
            onSome: (inner) => ({ ...reading, usage: inner, subcommands: [...subcommands, word] }),
        });
    const read = () => {
        const undashed = index === 1 && Option.contains(usage.undashed, true) && Option.exists(word.text, (text) => /^[A-Za-z]+$/v.test(text));
        const spelling = Option.getOrElse(word.text, () => (/^-(?:[^\-]|-[^\-=][^=]*=)/v.test(word.field.prefix) ? word.field.prefix : ''));
        const flags = () => (word.spells('--') ? { ...reading, isEnded: true, terminatorIndex: Option.some(operands.length) } : bindFlags(reading, word, words, index + 1, occurrences(usage, word, spelling, undashed)));
        return undashed || (spelling.startsWith('-') && spelling.length > 1) ? flags() : argument();
    };
    const consume = isEnded || Option.contains(usage.interspersed, 'disabled') ? argument : read;
    return index < reading.next ? reading : consume();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments };
