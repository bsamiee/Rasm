import { Array, Data, Number, Option, String, Struct } from 'effect';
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
type Reading = Pick<Arguments, 'subcommands' | 'flags' | 'terminatorIndex' | 'ambiguous'> & { readonly usage: Usage; readonly operands: readonly CommandWord[]; readonly isEnded: boolean; readonly next: number };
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
    static readonly spells =
        (...names: readonly string[]) =>
        (flag: Arguments['flags'][number]) =>
            names.includes(flag.spelling) || flag.spellings.some((name) => names.includes(name));

    static parse(usage: Option.Option<Usage>, words: readonly CommandWord[], cwd: Field): Arguments {
        const start: Reading = { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], terminatorIndex: Option.none(), isEnded: false, ambiguous: false, next: 1 };
        const { operands, ...read } = words.reduce(bind, start);
        const declared = Option.getOrElse(read.usage.operands, () => []).filter(meets(read, operands.length));
        const suffixes = Array.scanRight(declared, 0, (total, { count }) => total + (count === 'one' ? 1 : 0));
        const [consumed, positional] = Array.mapAccum(declared, 0, (from, argument, index) => {
            const { count } = argument;
            const maximum = { before: Math.max(0, Option.getOrElse(read.terminatorIndex, () => 0) - from), rest: Infinity, optional: 1, one: 1 }[count];
            const size = Number.clamp(operands.length - from - (suffixes[index + 1] ?? 0), { minimum: count === 'one' ? 1 : 0, maximum });
            const isTaken = (word: CommandWord) => !word.spells(...argument.terminators) && (!argument.roles.includes('assignment') || Scope.assignment.test(word.field.prefix));
            const accepted = Array.takeWhile(operands.slice(from, from + size), isTaken);
            return [from + accepted.length, { argument, words: accepted, isImplied: argument.count !== 'rest' || from === 0 }];
        });
        return new Arguments({ ...Struct.pick(read, ['subcommands', 'flags', 'terminatorIndex', 'ambiguous']), usage: Option.as(usage, read.usage), positional, extras: operands.slice(consumed), cwd });
    }

    // --- [WORDS]

    readonly #operandCount = this.positional.reduce((size, { words }) => size + words.length, this.extras.length);
    readonly #bound: readonly Bound[] = [...this.positional, ...this.flags.flatMap(({ alternatives, values }) => Array.fromNullishOr(alternatives.find(meets(this, this.#operandCount))).map((argument) => ({ argument, words: values, isImplied: true })))];

    readonly folder: Field = this.collect('directory')
        .flatMap(Struct.get('words'))
        .reduce((folder, { field }) => field.resolve(folder), this.cwd);

    get rest(): readonly CommandWord[] {
        return Option.match(this.terminatorIndex, { onNone: () => [], onSome: (count) => this.operands.slice(count).map(Struct.get('word')) });
    }

    get operands(): readonly { readonly word: CommandWord; readonly roles: UsageArgument['roles'] }[] {
        return [...this.positional.flatMap(({ argument, words }) => words.map((word) => ({ word, roles: argument.roles }))), ...this.extras.map((word) => ({ word, roles: [] }))];
    }

    get input(): Option.Option<UsageArgument> {
        const isFed = this.operands.some(({ word, roles }) => (roles.includes('read') && !word.spells('-')) || roles.includes('script') || roles.includes('shell'));
        return isFed ? Option.none() : this.#stream('input');
    }

    get output(): Option.Option<UsageArgument> {
        return this.#stream('output');
    }

    #stream(side: 'input' | 'output' | 'clears'): Option.Option<UsageArgument> {
        return Option.filter(Option.flatMap(this.usage, Struct.get(side)), meets(this, this.#operandCount));
    }

    collect(...roles: UsageArgument['roles']): readonly { readonly argument: UsageArgument; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return this.#bound.flatMap(({ argument, words }) => (Array.isReadonlyArrayNonEmpty(words) && argument.roles.some((role) => roles.includes(role)) ? [{ argument, words }] : []));
    }

    #follow(argument: UsageArgument): readonly CommandWord[] {
        const index = this.positional.findIndex((bound) => bound.argument === argument);
        return index === -1 ? [] : [...this.positional.slice(index + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        const urls = this.collect('host').flatMap(({ words }) => words.flatMap(({ field }) => (field.prefix.startsWith('file://') ? [field.drop('file://'.length)] : [])));
        return [...this.#paths('read', 'execute'), ...urls];
    }

    get writes(): readonly Field[] {
        const paths = this.#paths('write', 'create');
        const suffixes = this.collect('suffix').flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(Option.filter(text, String.isNonEmpty))));
        return [...paths, ...suffixes.flatMap((suffix) => paths.map((path) => backupPath(path, suffix)))];
    }

    get deletes(): readonly Field[] {
        return this.#paths('delete');
    }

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

    get host(): Option.Option<CommandWord> {
        return Option.map(Array.head(this.collect('host', 'container')), ({ words: [host] }) => host);
    }

    get cleared(): Option.Option<Parameter> {
        const clearedValue = Option.map(this.#stream('clears'), ({ roles }) => (roles.includes('unset') ? Parameter.unset : Parameter.unknown()));
        return Option.orElse(clearedValue, () => Option.as(this.host, Parameter.unknown()));
    }

    get environment(): readonly (readonly [name: string, value: Parameter])[] {
        const unset = this.collect('unset').flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(text)));
        const assigned = Array.getSomes(this.collect('assignment').flatMap(({ words }) => words.map((word) => word.splitAssignment())));
        return [...unset.map((name) => [name, Parameter.unset] as const), ...assigned.flatMap(({ name, value }) => Option.toArray(value).map((parameter) => [name, parameter] as const))];
    }

    // --- [CODE]

    get opaque(): boolean {
        const isUnstated = Option.isNone(Option.flatMap(this.usage, Struct.get('operands')));
        return isUnstated || this.ambiguous || Array.isReadonlyArrayNonEmpty(this.extras) || this.collect('code').length > 0 || (!this.isShell && this.files.length > 0) || Option.exists(this.input, ({ roles }) => roles.includes('code') || (roles.includes('command') && this.commands.length === 0));
    }

    get code(): readonly CommandWord[] {
        return this.collect('shell', 'script', 'code', 'variable').flatMap(({ words }) => words);
    }

    get commands(): readonly (readonly CommandWord[])[] {
        const tokens = this.#bound.filter(({ argument }) => argument.roles.includes('placeholder')).flatMap(({ argument, words }) => [...patternsOf(argument), ...words.flatMap(({ text }) => Option.toArray(Option.filter(text, String.isNonEmpty)).map(RegExp.escape))]);
        const input = Origin.Input();
        return this.collect('command').map(({ argument, words }) => {
            const sources = [...patternsOf(argument), ...tokens];
            const pattern = sources.length === 0 ? undefined : new RegExp(sources.map((source) => `(?:${source})`).join('|'), 'gu');
            const [fed, substitutions] = Array.mapAccum(words, false, (wasFed, word) => {
                const source = pattern === undefined ? word.field : Option.match(word.text, { onNone: () => word.field, onSome: Field.known });
                const replaced = pattern === undefined ? undefined : source.fill(pattern, input);
                return [wasFed || replaced?.isFed === true, replaced === undefined || replaced.field === source ? word : new CommandWord({ ...word, field: replaced.field })];
            });
            return argument.isInputAppended && !fed ? [...substitutions, CommandWord.inexact(Field.unknown(input))] : substitutions;
        });
    }

    get files(): readonly { readonly word: CommandWord; readonly path: Field; readonly operands: readonly CommandWord[] }[] {
        return this.collect('execute').map(({ argument, words: [word, ...operands] }) => ({ word, path: word.field.resolve(this.folder), operands: [...operands, ...this.#follow(argument)] }));
    }

    get isShell(): boolean {
        return Option.exists(this.usage, (usage) => usage.arguments.some(({ roles }) => roles.includes('shell')));
    }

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
    const isGiven = (names: readonly string[]) => (names.includes('--') && Option.isSome(terminatorIndex)) || flags.some(Arguments.spells(...names));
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
const patternsOf = ({ placeholders }: UsageArgument) => Option.toArray(placeholders).map(({ source }) => source);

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
        const candidates = words.slice(next, next + count);
        const following = Array.takeWhile(candidates, (candidate) => !candidate.spells(...terminators) && !(variadic && candidate.field.prefix.startsWith('-')));
        const flag = { spellings, spelling, word, values: [...inline, ...following], alternatives, depth: subcommands.length };
        const unresolved = Option.isNone(declared) && inline.length === 0 && Option.exists(Array.get(words, next), ({ text }) => !Option.exists(text, String.startsWith('-')));
        const consumed = following.length + (candidates[following.length]?.spells(...terminators) === true ? 1 : 0);
        return [{ next: next + consumed, ambiguous: ambiguous || unresolved }, flag];
    });
    return { ...reading, ...end, flags: [...reading.flags, ...flags] };
};
const bind = (reading: Reading, word: CommandWord, index: number, words: readonly CommandWord[]): Reading => {
    const { usage, operands, isEnded, subcommands } = reading;
    const argument = () =>
        Option.match(operands.length === 0 && !isEnded ? Option.flatMap(word.text, (text) => usage.command(text)) : Option.none(), {
            onNone: () => ({ ...reading, operands: [...operands, word], isEnded: isEnded || Option.exists(usage.interspersed, (count) => typeof count === 'number' && operands.length >= count) }),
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
